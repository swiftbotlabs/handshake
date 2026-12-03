// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { HandshakeEscrow } from "../src/HandshakeEscrow.sol";
import { HandshakeReactive } from "../src/HandshakeReactive.sol";
import { HandshakeBase } from "./Handshake.t.sol";
import { MockUSDC } from "./HandshakeToken.t.sol";

/// Stand-in for the Aave v3 Pool: the same Repay event (topic1 reserve, topic2 user = onBehalfOf, topic3 repayer = msg.sender,
/// data: amount, useATokens) and a settable health factor behind getUserAccountData.
contract MockAavePool {
    event Repay(address indexed reserve, address indexed user, address indexed repayer, uint256 amount, bool useATokens);

    mapping(address => uint256) public hf;

    function setHf(address u, uint256 h) external {
        hf[u] = h;
    }

    function getUserAccountData(address u) external view returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        return (0, 0, 0, 0, 0, hf[u]);
    }

    function repay(address asset, uint256 amount, uint256, address onBehalfOf) external returns (uint256) {
        emit Repay(asset, onBehalfOf, msg.sender, amount, false);
        return amount;
    }
}

contract AaveGuardTest is HandshakeBase {
    uint256 constant REPAY_T0 = uint256(keccak256("Repay(address,address,address,uint256,bool)"));
    address constant STRANGER = address(0x5757);
    address rescuer = address(0x4E5C);
    MockAavePool pool;
    MockUSDC usdc;

    function setUp() public override {
        super.setUp();
        vm.chainId(ESCROW_CHAIN); // the pool lives on the escrow's chain (Base), as on mainnet
        pool = new MockAavePool();
        usdc = new MockUSDC(0);
        usdc.mint(issuer, 1_000e6);
        vm.prank(issuer);
        usdc.approve(address(esc), type(uint256).max);
        pool.setHf(issuer, 2e18);
    }

    function _repayCond(uint256 minRepay) internal view returns (HandshakeEscrow.Condition memory) {
        return HandshakeEscrow.Condition({
            chainId: ESCROW_CHAIN, emitter: address(pool), topic0: REPAY_T0,
            matchTopic1: true, topic1: uint256(uint160(address(usdc))), winnerTopic: 3, minValue: minRepay
        });
    }

    function _postGuard(uint256 bounty, uint256 minRepay, address pool_, uint256 maxHf) internal returns (uint256 id) {
        vm.recordLogs();
        vm.prank(issuer);
        id = esc.postGuardToken("guard my Aave position", block.timestamp + 30 days, _repayCond(minRepay), address(usdc), bounty, issuer, pool_, maxHf);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
    }

    function _repay(address from, address onBehalfOf, uint256 amount) internal {
        vm.recordLogs();
        vm.prank(from);
        pool.repay(address(usdc), amount, 2, onBehalfOf);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
    }

    function _status(uint256 id) internal view returns (HandshakeEscrow.Status st, address winner) {
        (,,, st,, winner,) = esc.bounties(id);
    }

    // ---------------------------------------------------------------- the loop

    function test_guardPaysRescuerWhenArmedAndRepaid() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18); // position slides under the issuer's line
        vm.prank(rescuer);
        assertEq(esc.arm(id), 1.1e18);
        _repay(rescuer, issuer, 2.5e6);
        assertEq(sys.payloadCount(), 1);
        _deliverCallbacks();
        (HandshakeEscrow.Status st, address winner) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(winner, rescuer);
        assertEq(usdc.balanceOf(rescuer), 3e6);
        assertEq(rx.keyRefs(_guardKey()), 0); // closed and unsubscribed
    }

    function _guardKey() internal view returns (bytes32) {
        bytes32 k = keccak256(abi.encode(ESCROW_CHAIN, address(pool), REPAY_T0, true, uint256(uint160(address(usdc)))));
        return keccak256(abi.encode(k, uint256(uint160(issuer))));
    }

    function test_subscriptionPinsReserveAndOwner() public {
        _postGuard(3e6, 2e6, address(pool), 1.2e18);
        assertEq(rx.keyRefs(_guardKey()), 1);
        assertTrue(rx.pinned2(1));
        assertEq(rx.topic2Of(1), uint256(uint160(issuer)));
        uint256 n;
        for (uint256 i; ; ++i) {
            try sys.subs(i) returns (uint256 c, address e, uint256 t0, uint256 t1, uint256 t2, uint256 t3, bool live) {
                if (e == address(pool)) {
                    ++n;
                    assertTrue(live);
                    assertEq(c, ESCROW_CHAIN);
                    assertEq(t0, REPAY_T0);
                    assertEq(t1, uint256(uint160(address(usdc)))); // reserve = USDC
                    assertEq(t2, uint256(uint160(issuer))); // onBehalfOf = the protected owner
                    assertEq(t3, IGNORE); // any repayer
                }
            } catch {
                break;
            }
        }
        assertEq(n, 1);
    }

    function test_guardRefundsItselfAtDeadline() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        vm.warp(block.timestamp + 30 days + 1);
        _tick();
        _deliverCallbacks();
        (HandshakeEscrow.Status st,) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Refunded));
        assertEq(usdc.balanceOf(issuer), 1_000e6);
        assertEq(rx.keyRefs(_guardKey()), 0);
    }

    // ---------------------------------------------------------------- negatives

    function test_repayForSomeoneElseIsIgnored() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18);
        esc.arm(id);
        _repay(rescuer, STRANGER, 50e6); // a big repay, but on another position
        assertEq(sys.payloadCount(), 0);
        (HandshakeEscrow.Status st,) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open));
    }

    /// Positive control for the topic2 pin: the same Repay condition WITHOUT the pin (a plain postProofToken) pays that stranger repay.
    function test_control_withoutTopic2PinStrangerRepayWouldPay() public {
        vm.recordLogs();
        vm.prank(issuer);
        uint256 id = esc.postProofToken("unpinned", block.timestamp + 1 days, _repayCond(2e6), address(usdc), 3e6);
        _pipe(vm.getRecordedLogs(), ESCROW_CHAIN);
        _repay(rescuer, STRANGER, 50e6);
        assertEq(sys.payloadCount(), 1);
        _deliverCallbacks();
        (HandshakeEscrow.Status st, address winner) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(winner, rescuer);
    }

    function test_repayBelowMinimumIsIgnored() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18);
        esc.arm(id);
        _repay(rescuer, issuer, 2e6 - 1);
        assertEq(sys.payloadCount(), 0);
        _repay(rescuer, issuer, 2e6); // exactly the minimum counts
        assertEq(sys.payloadCount(), 1);
    }

    function test_ownRepayNeverPaysTheOwner() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18);
        esc.arm(id);
        vm.recordLogs();
        vm.prank(issuer);
        pool.repay(address(usdc), 5e6, 2, issuer); // the owner repays their own debt
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.expectEmit(true, true, false, false, address(rx));
        emit HandshakeReactive.ProofIgnored(id, issuer, 0);
        _pipe(logs, ESCROW_CHAIN);
        assertEq(sys.payloadCount(), 0); // filtered on Reactive: no callback
        // and the escrow refuses it a second time if such a callback ever arrived
        vm.prank(proxy);
        vm.expectEmit(true, false, false, true, address(esc));
        emit HandshakeEscrow.CallbackSkipped(id, "self repay");
        esc.settleProof(address(rx), id, issuer, bytes32(0));
        (HandshakeEscrow.Status st,) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open));
    }

    function test_unarmedRepayDoesNotPayAndGuardStaysCatchable() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        _repay(rescuer, issuer, 2.5e6); // healthy position, nobody armed: a tip-grab
        _deliverCallbacks();
        (HandshakeEscrow.Status st,) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open));
        // within the 5-minute in-flight hold a second proof is not sent
        _repay(rescuer, issuer, 2.5e6);
        assertEq(sys.payloadCount(), 1);
        vm.warp(block.timestamp + 5 minutes);
        pool.setHf(issuer, 1.05e18);
        esc.arm(id);
        _repay(rescuer, issuer, 2.5e6);
        _deliverCallbacks();
        address winner;
        (st, winner) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(winner, rescuer);
    }

    /// Positive control for the arm gate: the ungated variant (no pool) pays the same unarmed repay.
    function test_control_ungatedGuardPaysUnarmedRepay() public {
        uint256 id = _postGuard(3e6, 2e6, address(0), 0);
        _repay(rescuer, issuer, 2.5e6);
        _deliverCallbacks();
        (HandshakeEscrow.Status st, address winner) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(winner, rescuer);
        vm.expectRevert(HandshakeEscrow.NotGuard.selector);
        esc.arm(id);
    }

    function test_armOnlyWhenBelowTheLine() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.2e18);
        vm.expectRevert(abi.encodeWithSelector(HandshakeEscrow.HealthyPosition.selector, 1.2e18, 1.2e18));
        esc.arm(id);
        pool.setHf(issuer, 1.2e18 - 1);
        esc.arm(id);
        (,,, uint256 armedAt) = esc.guards(id);
        assertEq(armedAt, block.timestamp);
    }

    function test_armExpiresAfterWindow() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18);
        esc.arm(id);
        vm.warp(block.timestamp + 1 hours + 1);
        _repay(rescuer, issuer, 2.5e6);
        vm.expectEmit(true, false, false, true, address(esc));
        emit HandshakeEscrow.CallbackSkipped(id, "not armed");
        _deliverCallbacks();
        (HandshakeEscrow.Status st,) = _status(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open));
    }

    function test_armClosedOrNonGuardReverts() public {
        vm.expectRevert(HandshakeEscrow.NotGuard.selector);
        esc.arm(42);
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        vm.prank(issuer);
        esc.cancel(id);
        pool.setHf(issuer, 1e17);
        vm.expectRevert(abi.encodeWithSelector(HandshakeEscrow.NotOpen.selector, id, HandshakeEscrow.Status.Refunded));
        esc.arm(id);
    }

    function test_postGuardValidation() public {
        HandshakeEscrow.Condition memory c = _repayCond(2e6);
        uint256 dl = block.timestamp + 1 days;
        vm.startPrank(issuer);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, address(0), address(pool), 1.2e18); // no owner
        c.matchTopic1 = false;
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(pool), 1.2e18); // reserve not pinned: minValue has no unit
        c = _repayCond(2e6);
        c.winnerTopic = 2;
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(pool), 1.2e18); // winner = the owner topic
        c = _repayCond(2e6);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(pool), 0); // gate without a line
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(0), 1.2e18); // line without a pool
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(0xdead), 1.2e18); // pool without code
        c.emitter = address(usdc);
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(pool), 1.2e18); // HF pool != proof emitter
        c = _repayCond(2e6);
        c.chainId = 1;
        vm.expectRevert(HandshakeEscrow.BadCondition.selector);
        esc.postGuardToken("t", dl, c, address(usdc), 1e6, issuer, address(pool), 1.2e18); // proof on another chain than the HF read
        vm.stopPrank();
        assertEq(esc.nextId(), 1);
    }

    function test_forgedCallbackRefused() public {
        uint256 id = _postGuard(3e6, 2e6, address(pool), 1.2e18);
        pool.setHf(issuer, 1.1e18);
        esc.arm(id);
        vm.prank(rescuer); // not the callback proxy
        vm.expectRevert();
        esc.settleProof(address(rx), id, rescuer, bytes32(0));
    }

    /// Two guards on the same position share one subscription; plain bounties on the same Repay topic keep their own.
    function test_guardsShareOneSubscription() public {
        _postGuard(3e6, 2e6, address(pool), 1.2e18);
        _postGuard(1e6, 1e6, address(pool), 1.1e18);
        assertEq(rx.keyRefs(_guardKey()), 2);
        assertEq(rx.liveKeys(), 1);
        pool.setHf(issuer, 1.15e18);
        esc.arm(1); // only guard 1 is under its line (1.2); guard 2's line is 1.1
        vm.expectRevert();
        esc.arm(2);
        _repay(rescuer, issuer, 2.5e6); // proves both conditions: one callback each
        assertEq(sys.payloadCount(), 2);
        _deliverCallbacks();
        (HandshakeEscrow.Status s1,) = _status(1);
        (HandshakeEscrow.Status s2,) = _status(2);
        assertEq(uint8(s1), uint8(HandshakeEscrow.Status.Paid));
        assertEq(uint8(s2), uint8(HandshakeEscrow.Status.Open));
        assertEq(rx.keyRefs(_guardKey()), 1);
        assertEq(rx.liveKeys(), 1);
    }
}
