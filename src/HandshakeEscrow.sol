// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

/// @notice Holds bounty money apart from the escrow's own gas balance. The callback proxy bills the escrow contract
///         (AbstractPayer.pay draws on its balance), so keeping bounty funds here means a callback fee can never
///         eat into a bounty. Only the escrow that deployed it can move funds.
contract BountyVault {
    error OnlyEscrow();
    error TransferFailed();

    address public immutable escrow;

    constructor() {
        escrow = msg.sender;
    }

    receive() external payable {
        if (msg.sender != escrow) revert OnlyEscrow();
    }

    function release(address payable to_, uint256 amount_) external {
        if (msg.sender != escrow) revert OnlyEscrow();
        (bool ok,) = to_.call{ value: amount_ }("");
        if (!ok) revert TransferFailed();
    }

    /// @notice ERC-20 payout (USDC and friends). Accepts tokens that return nothing or true; anything else reverts.
    function releaseToken(address token_, address to_, uint256 amount_) external {
        if (msg.sender != escrow) revert OnlyEscrow();
        (bool ok, bytes memory ret) = token_.call(abi.encodeWithSelector(0xa9059cbb, to_, amount_)); // transfer(address,uint256)
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}

/// @notice The one Aave v3 Pool read the guard needs (health factor, 1e18 = 1.0). Any pool with this view works.
interface IHealthFactorPool {
    function getUserAccountData(address user)
        external
        view
        returns (uint256 totalCollateralBase, uint256 totalDebtBase, uint256 availableBorrowsBase, uint256 currentLiquidationThreshold, uint256 ltv, uint256 healthFactor);
}

/// @title HandshakeEscrow
/// @notice Bounties that settle themselves. Funds sit here; the paired reactive contract on Reactive Network
///         (a) pays a PROOF bounty the moment the chain shows the work was done (a matching event on any watched chain),
///         (b) refunds any bounty still open at its deadline, so nobody has to remember to cancel it.
///         JUDGED bounties are paid by the issuer's own accept(); only their expiry runs through Reactive.
/// @dev Callbacks arrive through the Reactive callback proxy. Every callback is guarded twice (proxy + reactive sender)
///      and re-checks its own condition here, so a late, duplicate or forged callback can never move funds twice.
contract HandshakeEscrow is AbstractCallback {
    enum Kind { Judged, Proof }
    enum Status { None, Open, Paid, Refunded }

    /// @notice What a PROOF bounty waits for: a log on `chainId` from `emitter` with `topic0`, optionally pinned on topic1,
    ///         whose `winnerTopic` holds the address to pay, and whose first data word is >= minValue.
    ///         winnerTopic 1-3 = indexed topic 1-3; 4-11 = non-indexed data word 0-7 (e.g. Aave's LiquidationCall names the
    ///         liquidator in data word 2, so winnerTopic 6 pays whoever liquidates the watched position).
    struct Condition {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        bool matchTopic1;
        uint256 topic1;
        uint8 winnerTopic;
        uint256 minValue;
    }

    struct Bounty {
        address payable issuer;
        uint96 deadline;
        Kind kind;
        Status status;
        uint256 amount;
        address winner;
        string title;
    }

    error NotIssuer();
    error NotOpen(uint256 id, Status status);
    error BadDeadline();
    error BadAmount();
    error BadCondition();
    error UnknownClaim();
    error TooEarly(uint256 id, uint256 deadline, uint256 nowTs);
    error BelowMinimum(uint256 sent, uint256 required);
    error WrongFee(uint256 sent, uint256 required);
    error TokenTransferFailed();
    error NotProof();
    error NotGuard();
    error HealthyPosition(uint256 healthFactor, uint256 maxHealthFactor);

    event BountyPosted(
        uint256 indexed id,
        address indexed issuer,
        uint8 indexed kind,
        uint256 amount,
        uint256 deadline,
        string title
    );
    /// @dev Separate event so the reactive contract can subscribe without decoding the title.
    event ProofCondition(
        uint256 indexed id,
        uint256 chainId,
        address emitter,
        uint256 topic0,
        bool matchTopic1,
        uint256 topic1,
        uint8 winnerTopic,
        uint256 minValue
    );
    event ClaimSubmitted(uint256 indexed id, uint256 indexed claimId, address indexed claimant, string uri);
    event BountyPaid(uint256 indexed id, address indexed winner, uint256 amount, uint8 indexed via, bytes32 proofTx);
    event BountyRefunded(uint256 indexed id, address indexed issuer, uint256 amount, uint8 indexed via);
    event CallbackSkipped(uint256 indexed id, string reason);
    /// @notice The posting fee stays in this contract's own balance, the gas float the callback proxy bills for every
    ///         settleProof / expireByReactive delivered here. Spam therefore pays for the callbacks it causes.
    event FeeCollected(uint256 indexed id, uint256 fee);
    /// @notice An ERC-20 bounty (e.g. USDC). BountyPosted carries the token amount actually received by the vault.
    event BountyToken(uint256 indexed id, address indexed token);
    /// @notice Surplus posting fees bought REACT for the watcher (sent to `reactFunder` for the reactive contract's address).
    event ReactFunded(address indexed reactive, uint256 amount);
    /// @notice Anti-front-running: once a PROOF bounty has any allowed claimant, only proofs that name an allowed address
    ///         pay. A bot that copies the claimant's job tx gets itself named in the log, so it is ignored (by the reactive
    ///         contract, which mirrors this event, and again here). Emitted before ProofCondition when posted together.
    event ClaimantAllowed(uint256 indexed id, address indexed claimant);
    /// @notice A GUARD bounty's condition: like ProofCondition, plus a pinned topic2 (the protected position's owner, e.g. Aave's
    ///         Repay.onBehalfOf). One event carries the whole condition, so the watcher can never subscribe without the pin.
    event ProofCondition2(
        uint256 indexed id,
        uint256 chainId,
        address emitter,
        uint256 topic0,
        bool matchTopic1,
        uint256 topic1,
        uint256 topic2,
        uint8 winnerTopic,
        uint256 minValue
    );
    /// @notice A guard bounty: pays whoever repays `user`'s debt on `pool`; with maxHealthFactor != 0, only after someone has
    ///         armed it while the position's health factor was below maxHealthFactor (read on this chain by arm()).
    event GuardSet(uint256 indexed id, address indexed pool, address indexed user, uint256 maxHealthFactor);
    event GuardArmed(uint256 indexed id, uint256 healthFactor, uint256 armedUntil);

    uint8 internal constant VIA_ISSUER = 0;
    uint8 internal constant VIA_REACTIVE = 1;

    BountyVault public immutable vault;
    /// @notice Smallest bounty accepted (anti-spam: each open bounty costs the network a subscription and a cron check).
    uint256 public immutable minBounty;
    /// @notice Flat fee per posted bounty, kept as callback gas (see FeeCollected). Bounty amount = msg.value - postFee.
    uint256 public immutable postFee;
    uint256 public feesCollected;
    /// @notice Fees -> REACT: a contract with `request(address)` payable that credits REACT to that address on Reactive Network
    ///         (Reactive's own faucet contract on the testnets; on mainnet whatever REACT on-ramp exists). Zero = off.
    address public immutable reactFunder;
    /// @notice Callback gas the escrow always keeps for itself; only fees above it are sent on to buy REACT.
    uint256 public immutable gasFloor;
    /// @notice Fees already sent on to buy REACT for the watcher.
    uint256 public feesToReact;
    /// @notice Sum of all OPEN bounty amounts; the vault balance always equals it (tested as an invariant).
    uint256 public openTotal;
    /// @notice ERC-20 bounties: the token of bounty id (zero = native ETH) and the open total per token, which the vault's
    ///         token balance always equals (tested as an invariant).
    mapping(uint256 => address) public tokenOf;
    mapping(address => uint256) public openTotalOf;
    uint256 public nextId = 1;
    mapping(uint256 => Bounty) public bounties;
    mapping(uint256 => Condition) public conditions;
    mapping(uint256 => address[]) internal _claimants;
    /// @notice PROOF bounties with an allowlist: only proofs naming an allowed address pay (see ClaimantAllowed).
    mapping(uint256 => bool) public restricted;
    mapping(uint256 => mapping(address => bool)) public allowed;

    /// @notice GUARD bounties (postGuardToken): the protected position. pool = 0 means no health-factor gate.
    struct Guard {
        address pool;
        address user;
        uint256 maxHealthFactor;
        uint256 armedAt;
    }

    mapping(uint256 => Guard) public guards;
    /// @notice How long an arm() stays valid: a repay proof settles only within this window after the health factor was seen low.
    uint256 public constant ARM_WINDOW = 1 hours;

    /// @notice SELF-EXECUTING guards: the owner pre-funds a repay of the guard's debt reserve. The reactive contract watches a
    ///         price feed (Chainlink AnswerUpdated) and, when a reported price is at or under `triggerPrice`, asks this
    ///         contract to repay. The price is only the trigger: the repay happens only if the health factor, read here on
    ///         this chain, is under the guard's line. The guard's bounty stays open as the fallback for third-party rescuers.
    struct AutoRepay {
        uint256 amount;
        address feed;
        int256 triggerPrice;
    }

    mapping(uint256 => AutoRepay) public autoRepays;

    event AutoRepaySet(uint256 indexed id, uint256 chainId, address feed, int256 triggerPrice, uint256 amount);
    /// @notice repaid = what the pool took; returned = what went back to the issuer (unused remainder, or all of it if the
    ///         pool refused the repay). Also emitted (repaid 0) when a closing guard hands back an unused auto-repay.
    event AutoRepaid(uint256 indexed id, address indexed user, uint256 repaid, uint256 healthFactor, uint256 returned);

    constructor(
        IPayable callbackProxy_,
        address reactive_,
        uint256 minBounty_,
        uint256 postFee_,
        address reactFunder_,
        uint256 gasFloor_
    ) payable AbstractCallback(callbackProxy_, reactive_) {
        vault = new BountyVault();
        minBounty = minBounty_ == 0 ? 1 : minBounty_;
        postFee = postFee_;
        reactFunder = reactFunder_;
        gasFloor = gasFloor_;
    }

    /// @notice Anyone may call: every wei of this contract's balance above `gasFloor` is posting-fee income (bounty money lives in
    ///         the vault), and it goes to `reactFunder`, which credits REACT to the reactive contract on Reactive Network. So the
    ///         people who post bounties pay for the watcher too. Also runs by itself on a post once the surplus reaches 10 fees.
    ///         Never reverts: a failing funder leaves the money here as callback gas.
    function fundReactive() public returns (uint256 sent) {
        if (reactFunder == address(0)) return 0;
        uint256 bal = address(this).balance;
        if (bal <= gasFloor) return 0;
        sent = bal - gasFloor;
        (bool ok,) = reactFunder.call{ value: sent }(abi.encodeWithSignature("request(address)", _CALLBACK_SENDER));
        if (!ok) return 0;
        feesToReact += sent;
        emit ReactFunded(_CALLBACK_SENDER, sent);
    }

    function _autoFund() internal {
        if (reactFunder != address(0) && postFee != 0 && address(this).balance >= gasFloor + 10 * postFee) fundReactive();
    }

    // ------------------------------------------------------------------ posting

    /// @notice Post a bounty judged by you. Pay it with accept(); if you never do, it refunds itself at the deadline.
    function postJudged(string calldata title_, uint256 deadline_) external payable returns (uint256 id) {
        id = _post(Kind.Judged, title_, deadline_);
    }

    /// @notice Post a bounty paid automatically to whoever the chain proves did the work.
    function postProof(string calldata title_, uint256 deadline_, Condition calldata c_) external payable returns (uint256 id) {
        _checkCondition(c_);
        id = _post(Kind.Proof, title_, deadline_);
        _setCondition(id, c_);
    }

    /// @notice postProof that pays only proofs naming one of `claimants_` (the front-running guard). The allowlist is
    ///         emitted before the condition, so the watcher knows it before it subscribes to the proof event.
    function postProofFor(string calldata title_, uint256 deadline_, Condition calldata c_, address[] calldata claimants_)
        external
        payable
        returns (uint256 id)
    {
        _checkCondition(c_);
        if (claimants_.length == 0) revert BadCondition();
        id = _post(Kind.Proof, title_, deadline_);
        _allow(id, claimants_);
        _setCondition(id, c_);
    }

    /// @notice The issuer adds allowed claimants to an open PROOF bounty (turns an open bounty into a restricted one).
    function allow(uint256 id_, address[] calldata claimants_) external {
        Bounty storage b = bounties[id_];
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != Status.Open) revert NotOpen(id_, b.status);
        if (b.kind != Kind.Proof) revert NotProof();
        if (claimants_.length == 0) revert BadCondition();
        _allow(id_, claimants_);
    }

    function _allow(uint256 id_, address[] calldata claimants_) internal {
        restricted[id_] = true;
        for (uint256 i; i < claimants_.length; ++i) {
            address who = claimants_[i];
            if (who == address(0)) revert BadCondition();
            if (allowed[id_][who]) continue;
            allowed[id_][who] = true;
            emit ClaimantAllowed(id_, who);
        }
    }

    function _setCondition(uint256 id_, Condition calldata c_) internal {
        conditions[id_] = c_;
        emit ProofCondition(id_, c_.chainId, c_.emitter, c_.topic0, c_.matchTopic1, c_.topic1, c_.winnerTopic, c_.minValue);
    }

    /// @notice Same as postJudged, paid in an ERC-20 (approve this escrow first). msg.value must equal postFee exactly.
    function postJudgedToken(string calldata title_, uint256 deadline_, address token_, uint256 amount_)
        external
        payable
        returns (uint256 id)
    {
        id = _postToken(Kind.Judged, title_, deadline_, token_, amount_);
    }

    /// @notice Same as postProof, paid in an ERC-20 (approve this escrow first). msg.value must equal postFee exactly.
    function postProofToken(string calldata title_, uint256 deadline_, Condition calldata c_, address token_, uint256 amount_)
        external
        payable
        returns (uint256 id)
    {
        _checkCondition(c_);
        id = _postToken(Kind.Proof, title_, deadline_, token_, amount_);
        _setCondition(id, c_);
    }

    /// @notice postProofToken with a claimant allowlist (see postProofFor).
    function postProofTokenFor(
        string calldata title_,
        uint256 deadline_,
        Condition calldata c_,
        address token_,
        uint256 amount_,
        address[] calldata claimants_
    ) external payable returns (uint256 id) {
        _checkCondition(c_);
        if (claimants_.length == 0) revert BadCondition();
        id = _postToken(Kind.Proof, title_, deadline_, token_, amount_);
        _allow(id, claimants_);
        _setCondition(id, c_);
    }

    /// @notice A standing GUARD bounty on your own lending position: pay `amount_` of `token_` to whoever repays at least
    ///         `c_.minValue` of `user_`'s debt (the proof event's topic2 must equal `user_`, e.g. Aave v3 Repay.onBehalfOf).
    ///         With `pool_` set, the repay pays only if someone called arm() (health factor below `maxHealthFactor_`, read
    ///         on this chain) at most ARM_WINDOW before the payout. The position owner repaying their own debt never pays.
    ///         c_ must pin topic1 (the reserve, so minValue has a unit) and name the winner elsewhere than topic1/topic2.
    function postGuardToken(
        string calldata title_,
        uint256 deadline_,
        Condition calldata c_,
        address token_,
        uint256 amount_,
        address user_,
        address pool_,
        uint256 maxHealthFactor_
    ) external payable returns (uint256 id) {
        _checkCondition(c_);
        if (user_ == address(0) || !c_.matchTopic1 || c_.winnerTopic == 2) revert BadCondition();
        if (pool_ == address(0)) {
            if (maxHealthFactor_ != 0) revert BadCondition();
        } else if (maxHealthFactor_ == 0 || pool_.code.length == 0 || c_.chainId != block.chainid || c_.emitter != pool_) {
            revert BadCondition(); // the health factor is read from the same pool whose event is the proof
        }
        id = _postToken(Kind.Proof, title_, deadline_, token_, amount_);
        guards[id] = Guard({ pool: pool_, user: user_, maxHealthFactor: maxHealthFactor_, armedAt: 0 });
        emit GuardSet(id, pool_, user_, maxHealthFactor_);
        conditions[id] = c_;
        emit ProofCondition2(
            id, c_.chainId, c_.emitter, c_.topic0, c_.matchTopic1, c_.topic1, uint256(uint160(user_)), c_.winnerTopic, c_.minValue
        );
    }

    /// @notice Anyone may arm an open guard bounty while the protected position's health factor is below the issuer's line.
    ///         A rescuer calls this, then repays; the payout callback a few seconds later checks the arm is fresh.
    function arm(uint256 id_) external returns (uint256 hf) {
        Guard storage g = guards[id_];
        if (g.pool == address(0)) revert NotGuard();
        Bounty storage b = bounties[id_];
        if (b.status != Status.Open || block.timestamp >= b.deadline) revert NotOpen(id_, b.status);
        (,,,,, hf) = IHealthFactorPool(g.pool).getUserAccountData(g.user);
        if (hf >= g.maxHealthFactor) revert HealthyPosition(hf, g.maxHealthFactor);
        g.armedAt = block.timestamp;
        emit GuardArmed(id_, hf, block.timestamp + ARM_WINDOW);
    }

    /// @notice The issuer of an open, health-factor-gated guard pre-funds a self-executing repay (see AutoRepay). One per
    ///         guard; the token is the guard's own (it must be the debt reserve the guard watches). Approve this escrow first.
    function setAutoRepay(uint256 id_, uint256 amount_, address feed_, int256 triggerPrice_) external {
        Bounty storage b = bounties[id_];
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != Status.Open) revert NotOpen(id_, b.status);
        Guard storage g = guards[id_];
        if (g.pool == address(0)) revert NotGuard();
        address token = tokenOf[id_];
        if (
            autoRepays[id_].amount != 0 || amount_ == 0 || feed_ == address(0) || triggerPrice_ <= 0
                || conditions[id_].topic1 != uint256(uint160(token))
        ) revert BadCondition();
        uint256 before = _balanceOf(token, address(vault));
        (bool ok, bytes memory ret) =
            token.call(abi.encodeWithSelector(0x23b872dd, msg.sender, address(vault), amount_)); // transferFrom
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TokenTransferFailed();
        uint256 received = _balanceOf(token, address(vault)) - before;
        if (received == 0) revert BadAmount();
        openTotalOf[token] += received;
        autoRepays[id_] = AutoRepay({ amount: received, feed: feed_, triggerPrice: triggerPrice_ });
        emit AutoRepaySet(id_, block.chainid, feed_, triggerPrice_, received);
    }

    /// @notice Called by Reactive when the watched feed reported a price at or under the trigger. Never reverts: anything
    ///         that does not apply is a CallbackSkipped no-op, and a repay the pool refuses sends the funds back to the issuer.
    function autoRepay(address reactive_, uint256 id_) external onlyServiceProvider onlyCallbackSender(reactive_) {
        AutoRepay storage a = autoRepays[id_];
        Bounty storage b = bounties[id_];
        if (a.amount == 0 || b.status != Status.Open) {
            emit CallbackSkipped(id_, "no auto repay");
            return;
        }
        if (block.timestamp >= b.deadline) {
            emit CallbackSkipped(id_, "past deadline");
            return;
        }
        Guard storage g = guards[id_];
        (,,,,, uint256 hf) = IHealthFactorPool(g.pool).getUserAccountData(g.user);
        if (hf >= g.maxHealthFactor) {
            emit CallbackSkipped(id_, "healthy"); // the price dipped, but this position is still above its line
            return;
        }
        uint256 amount = a.amount;
        a.amount = 0;
        address token = tokenOf[id_];
        openTotalOf[token] -= amount;
        // count tokens, not return values: what arrived from the vault, and what the pool really took
        uint256 held = _balanceOf(token, address(this));
        vault.releaseToken(token, address(this), amount);
        uint256 got = _balanceOf(token, address(this)) - held;
        held += got;
        if (_tokenCall(token, abi.encodeWithSelector(0x095ea7b3, g.pool, got))) { // approve
            (bool ok,) = g.pool.call(
                abi.encodeWithSignature("repay(address,uint256,uint256,address)", token, got, uint256(2), g.user)
            );
            ok; // a refused repay just leaves the tokens here, and they go back below
            _tokenCall(token, abi.encodeWithSelector(0x095ea7b3, g.pool, 0));
        }
        uint256 left = _balanceOf(token, address(this));
        uint256 repaid = held > left ? held - left : 0; // a pool that sends tokens in instead cannot make this revert
        if (repaid > got) repaid = got; // the allowance already caps it; never return more than arrived
        uint256 back = got - repaid;
        if (back != 0 && !_tokenCall(token, abi.encodeWithSelector(0xa9059cbb, b.issuer, back))) back = 0; // stays here
        emit AutoRepaid(id_, g.user, repaid, hf, back);
    }

    function _tokenCall(address token_, bytes memory data_) internal returns (bool) {
        (bool ok, bytes memory ret) = token_.call(data_);
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }

    /// An unused auto-repay goes back to the issuer when its guard closes (paid to a rescuer, refunded or cancelled).
    function _returnAutoRepay(uint256 id_, address to_) internal {
        uint256 amount = autoRepays[id_].amount;
        if (amount == 0) return;
        autoRepays[id_].amount = 0;
        address token = tokenOf[id_];
        openTotalOf[token] -= amount;
        vault.releaseToken(token, to_, amount);
        emit AutoRepaid(id_, guards[id_].user, 0, 0, amount);
    }

    function _postToken(Kind kind_, string calldata title_, uint256 deadline_, address token_, uint256 amount_)
        internal
        returns (uint256 id)
    {
        if (msg.value != postFee) revert WrongFee(msg.value, postFee);
        if (token_ == address(0) || token_.code.length == 0 || amount_ == 0) revert BadAmount();
        if (deadline_ <= block.timestamp || deadline_ > block.timestamp + 365 days) revert BadDeadline();
        id = nextId++;
        uint256 before = _balanceOf(token_, address(vault));
        (bool ok, bytes memory ret) =
            token_.call(abi.encodeWithSelector(0x23b872dd, msg.sender, address(vault), amount_)); // transferFrom
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TokenTransferFailed();
        uint256 received = _balanceOf(token_, address(vault)) - before; // fee-on-transfer tokens: record what arrived
        if (received == 0) revert BadAmount();
        tokenOf[id] = token_;
        openTotalOf[token_] += received;
        bounties[id] = Bounty({
            issuer: payable(msg.sender),
            deadline: uint96(deadline_),
            kind: kind_,
            status: Status.Open,
            amount: received,
            winner: address(0),
            title: title_
        });
        if (postFee != 0) {
            feesCollected += postFee;
            emit FeeCollected(id, postFee);
        }
        emit BountyToken(id, token_);
        emit BountyPosted(id, msg.sender, uint8(kind_), received, deadline_, title_);
        _autoFund();
    }

    function _balanceOf(address token_, address who_) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token_.staticcall(abi.encodeWithSelector(0x70a08231, who_)); // balanceOf
        if (!ok || ret.length < 32) revert TokenTransferFailed();
        return abi.decode(ret, (uint256));
    }

    function _checkCondition(Condition calldata c_) internal pure {
        if (c_.chainId == 0 || c_.emitter == address(0) || c_.topic0 == 0 || c_.winnerTopic < 1 || c_.winnerTopic > 11) {
            revert BadCondition();
        }
        if (c_.matchTopic1 && c_.winnerTopic == 1) revert BadCondition(); // the winner cannot also be the pinned topic
    }

    function _post(Kind kind_, string calldata title_, uint256 deadline_) internal returns (uint256 id) {
        if (msg.value == 0) revert BadAmount();
        if (msg.value < minBounty + postFee) revert BelowMinimum(msg.value, minBounty + postFee);
        if (deadline_ <= block.timestamp || deadline_ > block.timestamp + 365 days) revert BadDeadline();
        id = nextId++;
        uint256 amount = msg.value - postFee;
        (bool ok,) = payable(address(vault)).call{ value: amount }("");
        if (!ok) revert TransferFailed();
        openTotal += amount;
        bounties[id] = Bounty({
            issuer: payable(msg.sender),
            deadline: uint96(deadline_),
            kind: kind_,
            status: Status.Open,
            amount: amount,
            winner: address(0),
            title: title_
        });
        if (postFee != 0) {
            feesCollected += postFee;
            emit FeeCollected(id, postFee);
        }
        emit BountyPosted(id, msg.sender, uint8(kind_), amount, deadline_, title_);
        _autoFund();
    }

    // ------------------------------------------------------------------ judged flow

    function claim(uint256 id_, string calldata uri_) external returns (uint256 claimId) {
        Bounty storage b = bounties[id_];
        if (b.status != Status.Open || b.kind != Kind.Judged) revert NotOpen(id_, b.status);
        if (block.timestamp >= b.deadline) revert NotOpen(id_, b.status);
        _claimants[id_].push(msg.sender);
        claimId = _claimants[id_].length - 1;
        emit ClaimSubmitted(id_, claimId, msg.sender, uri_);
    }

    function accept(uint256 id_, uint256 claimId_) external {
        Bounty storage b = bounties[id_];
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != Status.Open) revert NotOpen(id_, b.status);
        if (claimId_ >= _claimants[id_].length) revert UnknownClaim();
        _payWinner(id_, b, _claimants[id_][claimId_], VIA_ISSUER, bytes32(0));
    }

    /// @notice The issuer may cancel early; the deadline refund still happens by itself if they don't.
    function cancel(uint256 id_) external {
        Bounty storage b = bounties[id_];
        if (msg.sender != b.issuer) revert NotIssuer();
        if (b.status != Status.Open) revert NotOpen(id_, b.status);
        _refund(id_, b, VIA_ISSUER);
    }

    // ------------------------------------------------------------------ reactive callbacks

    /// @notice Called by Reactive when the watched chain emitted the proof. First valid proof wins; later ones are no-ops.
    function settleProof(address reactive_, uint256 id_, address winner_, bytes32 proofTx_)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        Bounty storage b = bounties[id_];
        if (b.status != Status.Open || b.kind != Kind.Proof) {
            emit CallbackSkipped(id_, "not open");
            return;
        }
        if (block.timestamp >= b.deadline) {
            // Too late to pay; the expiry callback (or anyone, via expire) refunds instead.
            emit CallbackSkipped(id_, "past deadline");
            return;
        }
        if (winner_ == address(0)) {
            emit CallbackSkipped(id_, "no winner");
            return;
        }
        if (restricted[id_] && !allowed[id_][winner_]) {
            // Front-run or wrong claimant: the bounty stays open for an allowed claimant's proof.
            emit CallbackSkipped(id_, "claimant not allowed");
            return;
        }
        Guard storage g = guards[id_];
        if (g.user != address(0)) {
            if (winner_ == g.user || winner_ == address(this)) {
                emit CallbackSkipped(id_, "self repay"); // repaying your own debt never pays your own bounty
                return;
            }
            if (g.pool != address(0) && (g.armedAt == 0 || block.timestamp > g.armedAt + ARM_WINDOW)) {
                emit CallbackSkipped(id_, "not armed"); // health factor not seen below the line in the last ARM_WINDOW
                return;
            }
        }
        _payWinner(id_, b, winner_, VIA_REACTIVE, proofTx_);
    }

    /// @notice Called by Reactive's cron watcher after the deadline. Re-checked here against this chain's clock.
    function expireByReactive(address reactive_, uint256 id_) external onlyServiceProvider onlyCallbackSender(reactive_) {
        Bounty storage b = bounties[id_];
        if (b.status != Status.Open) {
            emit CallbackSkipped(id_, "not open");
            return;
        }
        if (block.timestamp < b.deadline) {
            emit CallbackSkipped(id_, "not yet due");
            return;
        }
        _refund(id_, b, VIA_REACTIVE);
    }

    /// @notice Fallback for when Reactive is down or unfunded: anyone may trigger a due refund. Funds only go to the issuer.
    function expire(uint256 id_) external {
        Bounty storage b = bounties[id_];
        if (b.status != Status.Open) revert NotOpen(id_, b.status);
        if (block.timestamp < b.deadline) revert TooEarly(id_, b.deadline, block.timestamp);
        _refund(id_, b, VIA_ISSUER);
    }

    // ------------------------------------------------------------------ views + funding

    function claimants(uint256 id_) external view returns (address[] memory) {
        return _claimants[id_];
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ internals

    function _payWinner(uint256 id_, Bounty storage b, address winner_, uint8 via_, bytes32 proofTx_) internal {
        b.status = Status.Paid;
        b.winner = winner_;
        uint256 amount = b.amount;
        b.amount = 0;
        address token = tokenOf[id_];
        if (token == address(0)) {
            openTotal -= amount;
            vault.release(payable(winner_), amount);
        } else {
            openTotalOf[token] -= amount;
            vault.releaseToken(token, winner_, amount);
        }
        emit BountyPaid(id_, winner_, amount, via_, proofTx_);
        _returnAutoRepay(id_, b.issuer);
    }

    function _refund(uint256 id_, Bounty storage b, uint8 via_) internal {
        b.status = Status.Refunded;
        uint256 amount = b.amount;
        b.amount = 0;
        address token = tokenOf[id_];
        if (token == address(0)) {
            openTotal -= amount;
            vault.release(b.issuer, amount);
        } else {
            openTotalOf[token] -= amount;
            vault.releaseToken(token, b.issuer, amount);
        }
        emit BountyRefunded(id_, b.issuer, amount, via_);
        _returnAutoRepay(id_, b.issuer);
    }
}
