// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { HandshakeEscrow } from "../src/HandshakeEscrow.sol";
import { HandshakeReactive } from "../src/HandshakeReactive.sol";
import { HandshakeBase } from "./Handshake.t.sol";
import { MockUSDC } from "./HandshakeToken.t.sol";

/// Aave v3 Pool stand-in that really takes the repaid tokens: repay() pulls min(amount, debt) from msg.sender, lowers the
/// debt, emits Aave's Repay event and returns what it took; with no debt it reverts, as Aave does.
contract MockAavePoolPull {
    event Repay(address indexed reserve, address indexed user, address indexed repayer, uint256 amount, bool useATokens);

    mapping(address => uint256) public hf;
    mapping(address => uint256) public debt;
    bool public overReport; // a pool that claims to have taken more than it was allowed

    function setOverReport(bool on) external {
        overReport = on;
    }

    function setHf(address u, uint256 h) external {
        hf[u] = h;
    }

    function setDebt(address u, uint256 d) external {
        debt[u] = d;
    }

    function getUserAccountData(address u) external view returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        return (0, debt[u], 0, 0, 0, hf[u]);
    }

    function repay(address asset, uint256 amount, uint256, address onBehalfOf) external returns (uint256 paid) {
        require(debt[onBehalfOf] != 0, "no debt");
        paid = amount < debt[onBehalfOf] ? amount : debt[onBehalfOf];
        require(MockUSDC(asset).transferFrom(msg.sender, address(this), paid), "pull");
        debt[onBehalfOf] -= paid;
        emit Repay(asset, onBehalfOf, msg.sender, paid, false);
        if (overReport) paid = amount * 2;
    }
}

/// Chainlink aggregator stand-in: just the event the reactive contract listens to.
contract MockAggregator {
    event AnswerUpdated(int256 indexed current, uint256 indexed roundId, uint256 updatedAt);

    uint256 public round;

    function push(int256 price) external {
        emit AnswerUpdated(price, ++round, block.timestamp);
    }
}

/// Self-executing guards (guard v2): the owner pre-funds a repay in the escrow; a feed price at or under the trigger makes the
/// reactive contract ask the escrow to repay, and the escrow repays only if the health factor it reads is under the line.
contract AaveGuardAutoTest is HandshakeBase {
    uint256 constant REPAY_T0 = uint256(keccak256("Repay(address,address,address,uint256,bool)"));
    uint256 constant ANSWER_T0 = uint256(keccak256("AnswerUpdated(int256,uint256,uint256)"));
    address rescuer = address(0x4E5C);
    MockAavePoolPull pool;
    MockAggregator feed;
    MockUSDC usdc;

    function setUp() public override {
        super.setUp();
        vm.chainId(ESCROW_CHAIN);
        pool = new MockAavePoolPull();
        feed = new MockAggregator();
        usdc = new MockUSDC(0);
        usdc.mint(issuer, 1_000e6);
        usdc.mint(rescuer, 100e6);
        vm.prank(issuer);
        usdc.approve(address(esc), type(uint256).max);
        vm.prank(rescuer);
        usdc.approve(address(pool), type(uint256).max);
        pool.setHf(issuer, 1.5e18);
        pool.setDebt(issuer, 50e6);
    }

    // ---------------------------------------------------------------- helpers

    function _guard() internal returns (uint256 id) {
        HandshakeEscrow.Condition memory c = HandshakeEscrow.Condition({
            chainId: ESCROW_CHAIN, emitter: address(pool), topic0: REPAY_T0,
            matchTopic1: true, topic1: uint256(uint160(address(usdc))), winnerTopic: 3, minValue: 2e6
        });
        vm.recordLogs();
        vm.prank(issuer);
        id = esc.postGuardToken("guard", block.timestamp + 30 days, c, address(usdc), 2.04e6, issuer, address(pool), 1.2e18);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
    }

    function _auto(uint256 id, uint256 amount, int256 trigger) internal {
        vm.recordLogs();
        vm.prank(issuer);
        esc.setAutoRepay(id, amount, address(feed), trigger);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
    }

    function _price(int256 p) internal {
        vm.recordLogs();
        feed.push(p);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
    }

    /// Deliver the pending callbacks one by one (as Base's callback proxy) and return the escrow's logs of the last one.
    function _deliver() internal returns (Vm.Log[] memory last) {
        uint256 n = sys.payloadCount();
        for (; delivered < n; ++delivered) {
            bytes memory p = sys.payloadAt(delivered);
            assembly { mstore(add(p, 36), sload(rx.slot)) }
            vm.recordLogs();
            vm.prank(proxy);
            (bool ok,) = address(esc).call(p);
            require(ok, "callback reverted");
            last = vm.getRecordedLogs();
            _pipe(last, ESCROW_CHAIN);
        }
    }

    function _feedLive() internal view returns (bool) {
        return sys.isLive(ESCROW_CHAIN, address(feed), ANSWER_T0, IGNORE);
    }

    function _skipped(Vm.Log[] memory logs, string memory reason) internal view returns (bool) {
        bytes32 t = keccak256("CallbackSkipped(uint256,string)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(esc) && logs[i].topics[0] == t
                && keccak256(bytes(abi.decode(logs[i].data, (string)))) == keccak256(bytes(reason))) return true;
        }
        return false;
    }

    function _books() internal view {
        assertEq(usdc.balanceOf(address(esc.vault())), esc.openTotalOf(address(usdc)), "vault == open books");
        assertEq(usdc.balanceOf(address(esc)), 0, "nothing parked in the escrow");
    }

    // ---------------------------------------------------------------- the loop

    function test_auto_repaysOnlyWhenPriceUnderTriggerAndHfUnderLine() public {
        uint256 id = _guard();
        _auto(id, 10e6, 1500e8);
        assertTrue(_feedLive());
        assertEq(rx.triggerOf(id), 1500e8);
        _books();

        _price(1600e8); // above the trigger: nothing
        assertEq(sys.payloadCount(), 0);

        _price(1490e8); // under the trigger, but HF 1.5 is above the line 1.2: the escrow refuses
        assertEq(sys.payloadCount(), 1);
        assertTrue(_skipped(_deliver(), "healthy"));
        (uint256 left,,) = esc.autoRepays(id);
        assertEq(left, 10e6);

        _price(1480e8); // within the 1-minute hold: no second request
        assertEq(sys.payloadCount(), 1);

        vm.warp(block.timestamp + 6 minutes);
        pool.setHf(issuer, 1.1e18);
        _price(1470e8);
        assertEq(sys.payloadCount(), 2);
        _deliver();
        assertEq(pool.debt(issuer), 40e6, "10 USDC of the owner's debt repaid by the escrow itself");
        (left,,) = esc.autoRepays(id);
        assertEq(left, 0);
        assertEq(rx.triggerOf(id), 0, "watcher dropped the feed after AutoRepaid");
        assertFalse(_feedLive());
        (,,, HandshakeEscrow.Status st,,,) = esc.bounties(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open), "the bounty stays as the fallback");
        _books();
    }

    function test_auto_escrowsOwnRepayNeverPaysTheBounty() public {
        uint256 id = _guard();
        _auto(id, 10e6, 1500e8);
        pool.setHf(issuer, 1.1e18);
        _price(1400e8);
        _deliver(); // the escrow's repay emits Repay(usdc, issuer, escrow, 10e6): piped back through react()
        assertEq(sys.payloadCount(), 1, "no settleProof requested for the escrow's own repay");
        // and the escrow refuses it a second time if a callback ever named itself
        vm.prank(rescuer);
        esc.arm(id);
        vm.recordLogs();
        vm.prank(proxy);
        esc.settleProof(address(rx), id, address(esc), bytes32(0));
        assertTrue(_skipped(vm.getRecordedLogs(), "self repay"));
        // a rescuer is still paid by the fallback bounty
        vm.recordLogs();
        vm.prank(rescuer);
        pool.repay(address(usdc), 2e6, 2, issuer);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
        _deliver();
        (,,, HandshakeEscrow.Status st,, address w,) = esc.bounties(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(w, rescuer);
        _books();
    }

    function test_auto_partialRepayReturnsTheRest() public {
        uint256 id = _guard();
        pool.setDebt(issuer, 4e6);
        _auto(id, 10e6, 1500e8);
        pool.setHf(issuer, 1.1e18);
        uint256 before = usdc.balanceOf(issuer);
        _price(1400e8);
        _deliver();
        assertEq(pool.debt(issuer), 0);
        assertEq(usdc.balanceOf(issuer), before + 6e6, "unused 6 USDC back to the owner");
        _books();
    }

    function test_auto_refusedRepayReturnsEverything() public {
        uint256 id = _guard();
        _auto(id, 10e6, 1500e8);
        pool.setDebt(issuer, 0); // the pool reverts: no debt
        pool.setHf(issuer, 1.1e18);
        uint256 before = usdc.balanceOf(issuer);
        _price(1400e8);
        _deliver(); // never reverts
        assertEq(usdc.balanceOf(issuer), before + 10e6);
        assertEq(usdc.allowance(address(esc), address(pool)), 0, "no allowance left behind");
        _books();
    }

    function test_auto_returnedWhenGuardRefundsOrPays() public {
        uint256 id = _guard();
        _auto(id, 10e6, 1500e8);
        uint256 before = usdc.balanceOf(issuer);
        vm.warp(block.timestamp + 31 days);
        _tick();
        _deliver(); // expiry refund: the bounty AND the unused auto-repay go back
        assertEq(usdc.balanceOf(issuer), before + 2.04e6 + 10e6);
        assertFalse(_feedLive(), "feed unsubscribed when the guard closed");
        _books();

        uint256 id2 = _guard();
        _auto(id2, 5e6, 1500e8);
        pool.setHf(issuer, 1.1e18);
        vm.prank(rescuer);
        esc.arm(id2);
        before = usdc.balanceOf(issuer);
        vm.recordLogs();
        vm.prank(rescuer);
        pool.repay(address(usdc), 2e6, 2, issuer);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
        _deliver(); // rescuer paid; the auto-repay goes back to the owner
        assertEq(usdc.balanceOf(issuer), before + 5e6);
        assertFalse(_feedLive());
        _books();
    }

    function test_auto_setupRules() public {
        uint256 id = _guard();
        vm.prank(rescuer);
        vm.expectRevert(HandshakeEscrow.NotIssuer.selector);
        esc.setAutoRepay(id, 1e6, address(feed), 1500e8);
        vm.startPrank(issuer);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.setAutoRepay(id, 1e6, address(feed), 0);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.setAutoRepay(id, 0, address(feed), 1500e8);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.setAutoRepay(id, 1e6, address(0), 1500e8);
        esc.setAutoRepay(id, 1e6, address(feed), 1500e8);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector); // one per guard
        esc.setAutoRepay(id, 1e6, address(feed), 1500e8);
        vm.stopPrank();
        // an ungated guard (no pool) cannot self-execute: there is no health factor to check
        HandshakeEscrow.Condition memory c = HandshakeEscrow.Condition({
            chainId: ESCROW_CHAIN, emitter: address(pool), topic0: REPAY_T0,
            matchTopic1: true, topic1: uint256(uint160(address(usdc))), winnerTopic: 3, minValue: 2e6
        });
        vm.startPrank(issuer);
        uint256 id2 = esc.postGuardToken("g", block.timestamp + 1 days, c, address(usdc), 1e6, issuer, address(0), 0);
        vm.expectRevert(HandshakeEscrow.NotGuard.selector);
        esc.setAutoRepay(id2, 1e6, address(feed), 1500e8);
        vm.stopPrank();
        // forged callbacks: only the proxy, only for this reactive contract
        vm.expectRevert();
        esc.autoRepay(address(rx), id);
        vm.prank(proxy);
        vm.expectRevert();
        esc.autoRepay(address(0xBAD), id);
    }

    function test_auto_feedSubscriptionIsCappedAndResumes() public {
        uint256 id = _guard();
        _auto(id, 10e6, 1000e8);
        rx.setEventCap(3, 1 hours);
        for (uint256 i; i < 4; ++i) _price(1600e8); // the 4th update trips the cap
        assertFalse(_feedLive(), "paused past the cap");
        assertEq(rx.pausedCount(), 1);
        vm.warp(block.timestamp + 61 minutes);
        _tick();
        assertTrue(_feedLive(), "resumed after the window");
        assertEq(rx.liveKeys(), 2); // the guard's Repay subscription + the feed
        id;
    }

    /// The auto-repay request has its own in-flight hold: a rescuer's repay right after it is still forwarded at once.
    function test_auto_requestDoesNotHoldARescuersProof() public {
        uint256 id = _guard();
        _auto(id, 1e6, 1500e8);
        pool.setHf(issuer, 1.1e18);
        _price(1400e8); // auto request (not delivered yet)
        vm.prank(rescuer);
        esc.arm(id);
        vm.recordLogs();
        vm.prank(rescuer);
        pool.repay(address(usdc), 2e6, 2, issuer);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
        assertEq(sys.payloadCount(), 2, "auto request + the rescuer's settleProof");
    }

    /// Callbacks that do not apply are no-ops: nothing left to repay, a closed guard, or a guard past its deadline.
    function test_auto_staleCallbacksAreNoOps() public {
        uint256 id = _guard();
        vm.prank(proxy);
        vm.recordLogs();
        esc.autoRepay(address(rx), id); // no auto-repay set
        assertTrue(_skipped(vm.getRecordedLogs(), "no auto repay"));
        _auto(id, 10e6, 1500e8);
        vm.warp(block.timestamp + 31 days); // past the deadline, not yet refunded
        vm.prank(proxy);
        vm.recordLogs();
        esc.autoRepay(address(rx), id);
        assertTrue(_skipped(vm.getRecordedLogs(), "past deadline"));
        (uint256 left,,) = esc.autoRepays(id);
        assertEq(left, 10e6);
        vm.prank(issuer);
        esc.expire(id); // refund: bounty + auto-repay back
        vm.prank(issuer);
        vm.expectRevert(abi.encodeWithSelector(HandshakeEscrow.NotOpen.selector, id, HandshakeEscrow.Status.Refunded));
        esc.setAutoRepay(id, 1e6, address(feed), 1500e8);
        _books();
    }

    /// The escrow never believes a pool that reports more than it was allowed to take, and a replayed AutoRepaySet is ignored.
    function test_auto_overReportingPoolAndDuplicateDelivery() public {
        uint256 id = _guard();
        vm.recordLogs();
        vm.prank(issuer);
        esc.setAutoRepay(id, 10e6, address(feed), 1500e8);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _pipe(logs, ESCROW_CHAIN);
        _pipe(logs, ESCROW_CHAIN); // duplicate delivery: one reference, one subscription
        assertEq(rx.keyRefs(keccak256(abi.encode("feed", ESCROW_CHAIN, address(feed)))), 1);
        pool.setOverReport(true);
        pool.setHf(issuer, 1.1e18);
        uint256 before = usdc.balanceOf(issuer);
        _price(1400e8);
        _deliver();
        assertEq(pool.debt(issuer), 40e6);
        assertEq(usdc.balanceOf(issuer), before, "nothing invented for the owner");
        _books();
    }
}
