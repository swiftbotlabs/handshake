// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { IPayer } from "@reactive/src/interfaces/IPayer.sol";

/// @title HandshakeReactive
/// @notice Runs on Reactive Network. Watches a HandshakeEscrow on its chain and does the two jobs nobody wants to babysit:
///         1. PROOF bounties: subscribes on the fly to whatever event the issuer named (any chain Reactive watches);
///            the first matching log pays the address it names, through a callback to the escrow.
///         2. DEADLINES: a Cron1000 tick (~17 min) finds bounties past their deadline and asks the escrow to refund them.
///         It mirrors escrow state from the escrow's own events, so it never needs a keeper, an off-chain server or a poll.
contract HandshakeReactive is AbstractReactive {
    // ---- topics
    uint256 internal constant CRON1000_TOPIC_0 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;
    address internal constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;
    uint256 public constant POSTED_TOPIC_0 = uint256(keccak256("BountyPosted(uint256,address,uint8,uint256,uint256,string)"));
    uint256 public constant CONDITION_TOPIC_0 =
        uint256(keccak256("ProofCondition(uint256,uint256,address,uint256,bool,uint256,uint8,uint256)"));
    uint256 public constant PAID_TOPIC_0 = uint256(keccak256("BountyPaid(uint256,address,uint256,uint8,bytes32)"));
    uint256 public constant REFUNDED_TOPIC_0 = uint256(keccak256("BountyRefunded(uint256,address,uint256,uint8)"));
    uint256 public constant ALLOWED_TOPIC_0 = uint256(keccak256("ClaimantAllowed(uint256,address)"));
    uint256 public constant CONDITION2_TOPIC_0 =
        uint256(keccak256("ProofCondition2(uint256,uint256,address,uint256,bool,uint256,uint256,uint8,uint256)"));

    uint256 public constant AUTOSET_TOPIC_0 = uint256(keccak256("AutoRepaySet(uint256,uint256,address,int256,uint256)"));
    uint256 public constant AUTODONE_TOPIC_0 = uint256(keccak256("AutoRepaid(uint256,address,uint256,uint256,uint256)"));
    /// Chainlink aggregators: AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt)
    uint256 public constant ANSWER_UPDATED_TOPIC_0 = uint256(keccak256("AnswerUpdated(int256,uint256,uint256)"));

    uint64 internal constant CALLBACK_GAS = 400_000;
    /// autoRepay reads the health factor and runs a real Aave repay: 359,748 gas measured on the 20 Nov replay, so it gets
    /// more headroom than settle/expire callbacks.
    uint64 internal constant AUTO_CALLBACK_GAS = 700_000;
    uint256 internal constant MAX_EXPIRIES_PER_TICK = 16;
    uint256 internal constant MAX_PROOFS_PER_LOG = 8;
    uint256 internal constant RETRY_AFTER = 3 hours;
    /// Guard bounties: the escrow may skip a proof ("not armed", "self repay") and the bounty must stay catchable, so the
    /// in-flight hold is short. Each extra proof costs its sender a real repay of at least minValue.
    uint256 internal constant GUARD_RETRY_AFTER = 5 minutes;
    /// Self-executing guards: at most one autoRepay request per minute. Short on purpose: on Base, Aave's WETH price source
    /// shows a new Chainlink answer ~30 s (152-155 blocks) after the aggregator's AnswerUpdated, so the first request can
    /// land while Aave still reads the old price and be refused as "healthy"; the next update a minute later retries.
    uint256 internal constant AUTO_RETRY_AFTER = 1 minutes;

    struct Watch {
        uint256 deadline;
        bool open;
        bool isProof;
        uint256 requestedAt; // last time we asked the escrow to settle or refund; 0 = never
    }

    /// Per-subscription event counter for the rate cap (one per condition key).
    struct Rate {
        uint64 windowStart;
        uint32 count;
        bool paused; // unsubscribed by the cap; re-subscribed on the first tick after the window
    }

    struct Condition {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        bool matchTopic1;
        uint256 topic1;
        uint8 winnerTopic;
        uint256 minValue;
    }

    error NotOwner();
    error EscrowAlreadySet();
    error BadCap();

    event EscrowLinked(uint256 indexed chainId, address indexed escrow);
    event Watching(uint256 indexed id, uint256 deadline, bool isProof);
    event ProofSeen(uint256 indexed id, address indexed winner, uint256 indexed txHash);
    event ExpiryRequested(uint256 indexed id, uint256 deadline);
    event Closed(uint256 indexed id);
    event CronSwitched(bool on);
    /// @notice A proof named an address that is not on the bounty's allowlist (e.g. a bot that copied the job tx).
    ///         No callback is sent, so a front-runner costs no destination gas and cannot block the real claimant.
    event ProofIgnored(uint256 indexed id, address indexed named, uint256 indexed txHash);
    event Funded(address indexed from, uint256 amount);
    event BurnRateSet(uint256 costPerTick, uint256 secondsPerTick, uint256 costPerEvent);
    event EventCapSet(uint256 maxEvents, uint256 window);
    /// @notice A proof subscription saw more than maxEventsPerWindow logs in one window (a busy event). Reactive bills every
    ///         delivered log, so the watcher unsubscribes it until the window ends; the bounty stays open and still refunds.
    event ProofThrottled(bytes32 indexed key, uint256 resumeAt);
    event ProofResumed(bytes32 indexed key);
    /// @notice A watched feed reported `price` <= the guard's trigger: the escrow is asked to run the pre-funded repay
    ///         (it repays only if the health factor it reads is under the line).
    event AutoRepayRequested(uint256 indexed id, int256 price);

    address public immutable owner;
    uint256 public escrowChainId;
    address public escrow;
    bool public cronOn;

    mapping(uint256 => Watch) public watches;
    mapping(uint256 => Condition) public conditions;
    uint256[] public openIds; // swap-and-pop list of open bounty ids
    mapping(uint256 => uint256) internal _openIndex; // id => index + 1
    mapping(bytes32 => uint256[]) internal _byKey; // condition key => proof bounty ids (closed ones are skipped lazily)
    mapping(bytes32 => uint256) public keyRefs; // open bounties per condition key; subscription lives while > 0
    mapping(uint256 => bool) public restricted; // mirrored from ClaimantAllowed
    mapping(uint256 => mapping(address => bool)) public allowed;
    /// @notice Guard bounties (ProofCondition2): the pinned topic2 (the protected position's owner).
    mapping(uint256 => bool) public pinned2;
    mapping(uint256 => uint256) public topic2Of;
    /// @notice Measured cost of one idle Cron1000 tick and the tick period, for fundedUntil(). Set from on-chain data.
    uint256 public costPerTick;
    uint256 public secondsPerTick;
    /// @notice Measured cost of one delivered proof-candidate log (Reactive bills every log a subscription delivers).
    uint256 public costPerEvent;
    /// @notice Rate cap per proof subscription: at most maxEventsPerWindow billed logs per eventWindow seconds, then the
    ///         subscription pauses until the window ends. This bounds the event bill, so fundedUntil() can budget for it.
    uint256 public maxEventsPerWindow = 10;
    uint256 public eventWindow = 1 hours;
    /// @notice Proof subscriptions that are open (keyRefs > 0), paused or not: each may bill up to the cap.
    uint256 public liveKeys;
    mapping(bytes32 => Rate) public rates;
    bytes32[] public pausedKeys;
    uint256 internal constant MAX_RESUMES_PER_TICK = 8;
    /// @notice Self-executing guards (AutoRepaySet): the price that triggers the escrow's pre-funded repay, the feed key, and
    ///         the last request (its own in-flight hold, separate from the proof hold so a rescuer's repay is never delayed).
    mapping(uint256 => int256) public triggerOf;
    mapping(uint256 => bytes32) public feedKeyOf;
    mapping(uint256 => uint256) public autoRequestedAt;
    /// feed key => (chain id, feed address), so a paused feed subscription can be restored
    mapping(bytes32 => uint256) internal _feedChain;
    mapping(bytes32 => address) internal _feedAddr;

    constructor() payable {
        owner = msg.sender;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ setup (a normal Reactive Network tx)

    /// @notice Link the escrow once it is deployed (it needs this contract's address first) and start watching it.
    function linkEscrow(uint256 chainId_, address escrow_) external onlyOwner {
        if (escrow != address(0)) revert EscrowAlreadySet();
        escrowChainId = chainId_;
        escrow = escrow_;
        SYSTEM.subscribe(chainId_, escrow_, POSTED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, CONDITION_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, PAID_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, REFUNDED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, ALLOWED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, CONDITION2_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, AUTOSET_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId_, escrow_, AUTODONE_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        _setCron(true);
        emit EscrowLinked(chainId_, escrow_);
    }

    /// @notice Cron ticks are billed even when idle; switch them off when nothing is open.
    function setCron(bool on_) external onlyOwner {
        _setCron(on_);
    }

    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Anyone can top up the REACT that pays for ticks and callbacks (e.g. the operator, from posting fees).
    receive() external payable override(AbstractPayer, IPayer) {
        emit Funded(msg.sender, msg.value);
    }

    function setBurnRate(uint256 costPerTick_, uint256 secondsPerTick_, uint256 costPerEvent_) external onlyOwner {
        costPerTick = costPerTick_;
        secondsPerTick = secondsPerTick_;
        costPerEvent = costPerEvent_;
        emit BurnRateSet(costPerTick_, secondsPerTick_, costPerEvent_);
    }

    /// @notice The cap can be tuned but never switched off: without it the event bill, and so the runway, is unbounded.
    function setEventCap(uint256 maxEvents_, uint256 window_) external onlyOwner {
        if (maxEvents_ == 0 || maxEvents_ > 1000 || window_ < 60 || window_ > 1 days) revert BadCap();
        maxEventsPerWindow = maxEvents_;
        eventWindow = window_;
        emit EventCapSet(maxEvents_, window_);
    }

    /// @notice Worst-case REACT billed per period (one cron tick): the idle tick, plus every open proof subscription
    ///         delivering its full cap of logs. Unit: wei of REACT per `period` seconds.
    function burnPerPeriod() public view returns (uint256 burn, uint256 period) {
        period = secondsPerTick != 0 ? secondsPerTick : eventWindow;
        if (cronOn) burn = costPerTick;
        // +1: the log that trips the cap is already billed when the watcher sees it
        burn += (liveKeys * (maxEventsPerWindow + 1) * costPerEvent * period) / eventWindow;
    }

    /// @notice Until when the watcher is paid for at its WORST-CASE rate: cron ticks plus every open proof subscription
    ///         at its capped event rate. (balance - debt) / burnPerPeriod whole periods. A busy event cannot drain it
    ///         sooner, because the cap unsubscribes a subscription that exceeds it. Posters compare it with their deadline;
    ///         past it, refunds fall back to the public expire(). type(uint256).max when nothing is billed.
    function fundedUntil() public view returns (uint256) {
        (uint256 burn, uint256 period) = burnPerPeriod();
        if (burn == 0) return type(uint256).max;
        uint256 owed = SYSTEM.debt(address(this));
        uint256 bal = address(this).balance;
        if (bal <= owed) return block.timestamp;
        return block.timestamp + ((bal - owed) / burn) * period;
    }

    function pausedCount() external view returns (uint256) {
        return pausedKeys.length;
    }

    function openCount() external view returns (uint256) {
        return openIds.length;
    }

    // ------------------------------------------------------------------ react

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        if (log_.topic0 == CRON1000_TOPIC_0 && log_.contractAddress == CRON_SOURCE) {
            _onTick();
            return;
        }
        if (log_.chainId == escrowChainId && log_.contractAddress == escrow) {
            if (log_.topic0 == POSTED_TOPIC_0) _onPosted(log_);
            else if (log_.topic0 == CONDITION_TOPIC_0) _onCondition(log_);
            else if (log_.topic0 == PAID_TOPIC_0 || log_.topic0 == REFUNDED_TOPIC_0) _close(log_.topic1);
            else if (log_.topic0 == ALLOWED_TOPIC_0) _onAllowed(log_);
            else if (log_.topic0 == CONDITION2_TOPIC_0) _onCondition2(log_);
            else if (log_.topic0 == AUTOSET_TOPIC_0) _onAutoSet(log_);
            else if (log_.topic0 == AUTODONE_TOPIC_0) _dropAuto(log_.topic1);
            return;
        }
        if (log_.topic0 == ANSWER_UPDATED_TOPIC_0) {
            bytes32 fk = _feedKey(log_.chainId, log_.contractAddress);
            if (keyRefs[fk] != 0) _onPrice(log_, fk);
        }
        _onProofCandidate(log_);
    }

    // ------------------------------------------------------------------ escrow mirror

    function _onPosted(LogRecord calldata log_) internal {
        uint256 id = log_.topic1;
        (, uint256 deadline,) = abi.decode(log_.data, (uint256, uint256, string));
        bool isProof = log_.topic3 == 1;
        Watch storage w = watches[id];
        if (w.deadline != 0) return; // duplicate delivery
        w.deadline = deadline;
        w.open = true;
        w.isProof = isProof;
        openIds.push(id);
        _openIndex[id] = openIds.length;
        emit Watching(id, deadline, isProof);
    }

    function _onCondition(LogRecord calldata log_) internal {
        uint256 id = log_.topic1;
        (
            uint256 chainId,
            address emitter,
            uint256 topic0,
            bool matchTopic1,
            uint256 topic1,
            uint8 winnerTopic,
            uint256 minValue
        ) = abi.decode(log_.data, (uint256, address, uint256, bool, uint256, uint8, uint256));
        if (conditions[id].chainId != 0) return; // duplicate delivery
        conditions[id] = Condition(chainId, emitter, topic0, matchTopic1, topic1, winnerTopic, minValue);
        _addCondition(id);
    }

    function _onCondition2(LogRecord calldata log_) internal {
        uint256 id = log_.topic1;
        (
            uint256 chainId,
            address emitter,
            uint256 topic0,
            bool matchTopic1,
            uint256 topic1,
            uint256 topic2,
            uint8 winnerTopic,
            uint256 minValue
        ) = abi.decode(log_.data, (uint256, address, uint256, bool, uint256, uint256, uint8, uint256));
        if (conditions[id].chainId != 0) return; // duplicate delivery
        conditions[id] = Condition(chainId, emitter, topic0, matchTopic1, topic1, winnerTopic, minValue);
        pinned2[id] = true;
        topic2Of[id] = topic2;
        _addCondition(id);
    }

    function _addCondition(uint256 id_) internal {
        bytes32 key = _keyOf(id_);
        _byKey[key].push(id_);
        if (keyRefs[key]++ == 0) {
            ++liveKeys;
            _subscription(id_, true);
        }
    }

    function _onAllowed(LogRecord calldata log_) internal {
        restricted[log_.topic1] = true;
        allowed[log_.topic1][address(uint160(log_.topic2))] = true;
    }

    function _close(uint256 id_) internal {
        Watch storage w = watches[id_];
        if (!w.open) return;
        w.open = false;
        uint256 idx = _openIndex[id_];
        if (idx != 0) {
            uint256 last = openIds[openIds.length - 1];
            openIds[idx - 1] = last;
            _openIndex[last] = idx;
            openIds.pop();
            delete _openIndex[id_];
        }
        if (conditions[id_].chainId != 0) {
            bytes32 key = _keyOf(id_);
            if (keyRefs[key] > 0 && --keyRefs[key] == 0) {
                --liveKeys;
                // a paused key is already unsubscribed; its pausedKeys entry is dropped lazily on the next tick
                if (!rates[key].paused) _subscription(id_, false);
                delete rates[key];
                delete _byKey[key];
            }
        }
        _dropAuto(id_);
        emit Closed(id_);
    }

    // ------------------------------------------------------------------ proof bounties

    function _onProofCandidate(LogRecord calldata log_) internal {
        // A log can match a pinned-topic1 subscription and a wildcard one, each with or without a topic2 pin; check all keys.
        bytes32 pinned = _key(log_.chainId, log_.contractAddress, log_.topic0, true, log_.topic1);
        bytes32 wild = _key(log_.chainId, log_.contractAddress, log_.topic0, false, 0);
        bytes32 pinned2Key = keccak256(abi.encode(pinned, log_.topic2));
        bytes32 wild2Key = keccak256(abi.encode(wild, log_.topic2));
        // Count the billed log against every live key it could have come through (over-counting is the safe side),
        // and pause a key past its cap. The log itself is already paid for, so it is still evaluated below.
        if (keyRefs[pinned] != 0) _meter(pinned);
        if (keyRefs[wild] != 0) _meter(wild);
        if (keyRefs[pinned2Key] != 0) _meter(pinned2Key);
        if (keyRefs[wild2Key] != 0) _meter(wild2Key);
        _tryKey(log_, pinned);
        _tryKey(log_, wild);
        _tryKey(log_, pinned2Key);
        _tryKey(log_, wild2Key);
    }

    function _meter(bytes32 key_) internal {
        Rate storage r = rates[key_];
        if (block.timestamp >= uint256(r.windowStart) + eventWindow) {
            r.windowStart = uint64(block.timestamp);
            r.count = 0;
        }
        if (++r.count > maxEventsPerWindow && !r.paused) {
            r.paused = true;
            pausedKeys.push(key_);
            if (_feedAddr[key_] != address(0)) _feedSubscription(key_, false);
            else _subscription(_byKey[key_][0], false);
            emit ProofThrottled(key_, uint256(r.windowStart) + eventWindow);
        }
    }

    /// Re-subscribe paused keys whose window has ended; drop entries whose bounties all closed meanwhile.
    function _resume() internal {
        uint256 done;
        uint256 i;
        while (i < pausedKeys.length && done < MAX_RESUMES_PER_TICK) {
            bytes32 key = pausedKeys[i];
            Rate storage r = rates[key];
            if (r.paused && block.timestamp < uint256(r.windowStart) + eventWindow) {
                ++i;
                continue;
            }
            ++done;
            pausedKeys[i] = pausedKeys[pausedKeys.length - 1];
            pausedKeys.pop();
            if (!r.paused || keyRefs[key] == 0) continue; // closed while paused (rates deleted) : nothing to restore
            r.paused = false;
            r.windowStart = uint64(block.timestamp);
            r.count = 0;
            if (_feedAddr[key] != address(0)) _feedSubscription(key, true);
            else _subscription(_byKey[key][0], true);
            emit ProofResumed(key);
        }
    }

    function _tryKey(LogRecord calldata log_, bytes32 key_) internal {
        uint256[] storage ids = _byKey[key_];
        uint256 n = ids.length;
        uint256 sent;
        for (uint256 i; i < n && sent < MAX_PROOFS_PER_LOG; ++i) {
            uint256 id = ids[i];
            Watch storage w = watches[id];
            if (!w.open || block.timestamp >= w.deadline) continue;
            if (w.requestedAt != 0 && block.timestamp < w.requestedAt + (pinned2[id] ? GUARD_RETRY_AFTER : RETRY_AFTER)) {
                continue; // one in flight
            }
            Condition storage c = conditions[id];
            uint256 raw;
            if (c.winnerTopic <= 3) {
                if (log_.opCode <= c.winnerTopic) continue; // the log has no such topic
                raw = c.winnerTopic == 1 ? log_.topic1 : (c.winnerTopic == 2 ? log_.topic2 : log_.topic3);
            } else {
                uint256 w = uint256(c.winnerTopic - 4) * 32; // a non-indexed data word, e.g. Aave's liquidator
                if (log_.data.length < w + 32) continue;
                raw = abi.decode(log_.data[w:w + 32], (uint256));
                if (raw >> 160 != 0) continue; // not an address
            }
            if (c.minValue != 0) {
                if (log_.data.length < 32) continue;
                if (abi.decode(log_.data[:32], (uint256)) < c.minValue) continue;
            }
            address winner = address(uint160(raw));
            if (winner == address(0)) continue;
            if ((restricted[id] && !allowed[id][winner]) || (pinned2[id] && (raw == topic2Of[id] || winner == escrow))) {
                // not on the allowlist, or a guard's owner repaying their own debt: no callback, no destination gas
                emit ProofIgnored(id, winner, log_.txHash);
                continue;
            }
            w.requestedAt = block.timestamp;
            ++sent;
            emit ProofSeen(id, winner, log_.txHash);
            _callback(abi.encodeWithSignature(
                "settleProof(address,uint256,address,bytes32)", address(0), id, winner, bytes32(log_.txHash)
            ));
        }
    }

    // ------------------------------------------------------------------ self-executing guards

    function _onAutoSet(LogRecord calldata log_) internal {
        uint256 id = log_.topic1;
        (uint256 chainId, address feed, int256 trigger,) = abi.decode(log_.data, (uint256, address, int256, uint256));
        if (feedKeyOf[id] != bytes32(0) || !watches[id].open || trigger <= 0) return; // duplicate, closed, or nonsense
        bytes32 fk = _feedKey(chainId, feed);
        feedKeyOf[id] = fk;
        triggerOf[id] = trigger;
        _byKey[fk].push(id);
        if (keyRefs[fk]++ == 0) {
            ++liveKeys; // a feed subscription is billed like a proof subscription, and capped the same way
            _feedChain[fk] = chainId;
            _feedAddr[fk] = feed;
            _feedSubscription(fk, true);
        }
    }

    /// The pre-funded repay ran (or went back to the issuer), or the guard closed: stop watching its price.
    function _dropAuto(uint256 id_) internal {
        bytes32 fk = feedKeyOf[id_];
        if (fk == bytes32(0) || triggerOf[id_] == 0) return;
        triggerOf[id_] = 0;
        if (keyRefs[fk] > 0 && --keyRefs[fk] == 0) {
            --liveKeys;
            if (!rates[fk].paused) _feedSubscription(fk, false);
            delete rates[fk];
            delete _byKey[fk];
        }
    }

    function _onPrice(LogRecord calldata log_, bytes32 fk_) internal {
        _meter(fk_);
        int256 price = int256(log_.topic1);
        uint256[] storage ids = _byKey[fk_];
        uint256 n = ids.length;
        uint256 sent;
        for (uint256 i; i < n && sent < MAX_PROOFS_PER_LOG; ++i) {
            uint256 id = ids[i];
            Watch storage w = watches[id];
            int256 trigger = triggerOf[id];
            if (trigger == 0 || !w.open || block.timestamp >= w.deadline || price > trigger) continue;
            if (autoRequestedAt[id] != 0 && block.timestamp < autoRequestedAt[id] + AUTO_RETRY_AFTER) continue;
            autoRequestedAt[id] = block.timestamp;
            ++sent;
            emit AutoRepayRequested(id, price);
            _callbackWithGas(abi.encodeWithSignature("autoRepay(address,uint256)", address(0), id), AUTO_CALLBACK_GAS);
        }
    }

    function _feedKey(uint256 chainId_, address feed_) internal pure returns (bytes32) {
        return keccak256(abi.encode("feed", chainId_, feed_));
    }

    function _feedSubscription(bytes32 fk_, bool on_) internal {
        if (on_) SYSTEM.subscribe(_feedChain[fk_], _feedAddr[fk_], ANSWER_UPDATED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        else SYSTEM.unsubscribe(_feedChain[fk_], _feedAddr[fk_], ANSWER_UPDATED_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    // ------------------------------------------------------------------ deadlines

    function _onTick() internal {
        if (pausedKeys.length != 0) _resume();
        uint256 n = openIds.length;
        uint256 sent;
        for (uint256 i; i < n && sent < MAX_EXPIRIES_PER_TICK; ++i) {
            uint256 id = openIds[i];
            Watch storage w = watches[id];
            if (block.timestamp < w.deadline) continue;
            if (w.requestedAt != 0 && block.timestamp < w.requestedAt + RETRY_AFTER) continue;
            w.requestedAt = block.timestamp;
            ++sent;
            emit ExpiryRequested(id, w.deadline);
            _callback(abi.encodeWithSignature("expireByReactive(address,uint256)", address(0), id));
        }
    }

    // ------------------------------------------------------------------ helpers

    function _callback(bytes memory payload_) internal {
        _callbackWithGas(payload_, CALLBACK_GAS);
    }

    function _callbackWithGas(bytes memory payload_, uint64 gas_) internal {
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: escrowChainId,
            recipient: escrow,
            gasLimit: gas_,
            payload: payload_
        }));
    }

    function _setCron(bool on_) internal {
        if (on_ == cronOn) return;
        cronOn = on_;
        if (on_) {
            SYSTEM.subscribe(block.chainid, CRON_SOURCE, CRON1000_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        } else {
            SYSTEM.unsubscribe(block.chainid, CRON_SOURCE, CRON1000_TOPIC_0, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        emit CronSwitched(on_);
    }

    /// The subscription key of a bounty's condition; a guard's topic2 pin makes it a different key (and subscription).
    function _keyOf(uint256 id_) internal view returns (bytes32 k) {
        Condition storage c = conditions[id_];
        k = _key(c.chainId, c.emitter, c.topic0, c.matchTopic1, c.topic1);
        if (pinned2[id_]) k = keccak256(abi.encode(k, topic2Of[id_]));
    }

    function _subscription(uint256 id_, bool on_) internal {
        Condition storage c = conditions[id_];
        uint256 t1 = c.matchTopic1 ? c.topic1 : REACTIVE_IGNORE;
        uint256 t2 = pinned2[id_] ? topic2Of[id_] : REACTIVE_IGNORE;
        if (on_) SYSTEM.subscribe(c.chainId, c.emitter, c.topic0, t1, t2, REACTIVE_IGNORE);
        else SYSTEM.unsubscribe(c.chainId, c.emitter, c.topic0, t1, t2, REACTIVE_IGNORE);
    }

    function _key(uint256 chainId_, address emitter_, uint256 topic0_, bool pinned_, uint256 topic1_)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(chainId_, emitter_, topic0_, pinned_, pinned_ ? topic1_ : 0));
    }
}
