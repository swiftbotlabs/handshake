// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm, console2 } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { HandshakeEscrow } from "../src/HandshakeEscrow.sol";
import { HandshakeReactive } from "../src/HandshakeReactive.sol";
import { MockSystem } from "./Handshake.t.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf) external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf) external returns (uint256);
    function getUserAccountData(address user)
        external
        view
        returns (uint256 totalCollateralBase, uint256 totalDebtBase, uint256 availableBorrowsBase, uint256 currentLiquidationThreshold, uint256 ltv, uint256 healthFactor);
    function getConfiguration(address asset) external view returns (uint256);
}

interface IERC20 {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// Base MAINNET fork test (reads only; nothing is broadcast):
///   forge test --match-contract AaveGuardForkTest --fork-url https://mainnet.base.org -vv
/// Skipped (not failed) when not run on a Base fork, so a plain `forge test` stays offline.
/// Real Aave v3 Pool, real USDC and WETH on Base; the Reactive side is the same ReactVM harness the other tests use
/// (a mock system contract records subscriptions + callback requests; callbacks are delivered by pranking Base's callback proxy).
contract AaveGuardForkTest is Test {
    address constant POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5; // Aave v3 Pool, Base
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913; // USDC, Base
    address constant WETH = 0x4200000000000000000000000000000000000006; // WETH, Base
    address constant PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068; // Reactive callback proxy on Base
    address constant SYS = 0x8888888888888888888888888888888888888888;
    uint256 constant BASE = 8453;
    bytes32 constant REPAY_T0 = keccak256("Repay(address,address,address,uint256,bool)");

    MockSystem sys;
    HandshakeReactive rx;
    HandshakeEscrow esc;
    address owner = makeAddr("position-owner");
    address rescuer = makeAddr("rescuer");
    address other = makeAddr("someone-else");
    uint256 delivered;

    function setUp() public {
        if (block.chainid != BASE) {
            vm.skip(true);
            return;
        }
        MockSystem impl = new MockSystem();
        vm.etch(SYS, address(impl).code);
        sys = MockSystem(payable(SYS));
        rx = new HandshakeReactive();
        esc = new HandshakeEscrow(IPayable(payable(PROXY)), address(rx), 1, 0, address(0), 0);
        rx.linkEscrow(BASE, address(esc));
    }

    // ---- plumbing (as in Handshake.t.sol, for chain 8453)
    function _pipe(Vm.Log[] memory logs) internal returns (uint256 repays) {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            IReactive.LogRecord memory r;
            r.chainId = BASE;
            r.contractAddress = l.emitter;
            r.opCode = l.topics.length;
            if (l.topics.length > 0) r.topic0 = uint256(l.topics[0]);
            if (l.topics.length > 1) r.topic1 = uint256(l.topics[1]);
            if (l.topics.length > 2) r.topic2 = uint256(l.topics[2]);
            if (l.topics.length > 3) r.topic3 = uint256(l.topics[3]);
            r.data = l.data;
            r.txHash = uint256(keccak256(abi.encode(i, l.data)));
            if (l.emitter == POOL && l.topics[0] == REPAY_T0) ++repays;
            vm.prank(SYS);
            rx.react(r);
        }
    }

    function _deliverCallbacks() internal {
        uint256 n = sys.payloadCount();
        for (; delivered < n; ++delivered) {
            bytes memory p = sys.payloadAt(delivered);
            assembly { mstore(add(p, 36), sload(rx.slot)) }
            vm.recordLogs();
            vm.prank(PROXY);
            (bool ok,) = address(esc).call(p);
            require(ok, "callback reverted");
            _pipe(vm.getRecordedLogs());
        }
    }

    function _hf(address who) internal view returns (uint256 hf) {
        (,,,,, hf) = IAavePool(POOL).getUserAccountData(who);
    }

    /// Supply WETH and borrow USDC for `who` on the real pool; borrowBps = share of the available borrow (in bps).
    function _openPosition(address who, uint256 weth, uint256 usdcBorrow) internal {
        deal(WETH, who, weth);
        vm.startPrank(who);
        IERC20(WETH).approve(POOL, weth);
        IAavePool(POOL).supply(WETH, weth, who, 0);
        IAavePool(POOL).borrow(USDC, usdcBorrow, 2, 0, who);
        vm.stopPrank();
    }

    function _repayFrom(address from, address onBehalfOf, uint256 amount) internal returns (Vm.Log[] memory logs) {
        deal(USDC, from, IERC20(USDC).balanceOf(from) + amount);
        vm.startPrank(from);
        IERC20(USDC).approve(POOL, amount);
        vm.recordLogs();
        IAavePool(POOL).repay(USDC, amount, 2, onBehalfOf);
        logs = vm.getRecordedLogs();
        vm.stopPrank();
    }

    function _repayLog(Vm.Log[] memory logs) internal pure returns (Vm.Log memory l) {
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == POOL && logs[i].topics.length == 4 && logs[i].topics[0] == REPAY_T0) {
                l = logs[i];
                ++found;
            }
        }
        require(found == 1, "expected exactly one Repay log");
    }

    function test_fork_guardLoopOnRealAavePool() public {
        console2.log("Base block", block.number);
        uint256 cfg = IAavePool(POOL).getConfiguration(WETH);
        console2.log("WETH reserve: LTV bps", cfg & 0xffff);
        console2.log("WETH reserve: liquidation threshold bps", (cfg >> 16) & 0xffff);
        console2.log("WETH reserve: liquidation bonus bps (10000 = none)", (cfg >> 32) & 0xffff);

        // (a) the owner opens a small real position: ~0.003 WETH collateral, 2 USDC debt
        _openPosition(owner, 0.003 ether, 2e6);
        uint256 hf0 = _hf(owner);
        console2.log("owner HF after 2 USDC borrow (1e18 = 1.0)", hf0);
        assertGt(hf0, 1.2e18);

        // the owner posts the guard: 2.10 USDC to whoever repays >= 2 USDC of my USDC debt, armed below HF 1.2
        deal(USDC, owner, IERC20(USDC).balanceOf(owner) + 10e6);
        HandshakeEscrow.Condition memory c = HandshakeEscrow.Condition({
            chainId: BASE, emitter: POOL, topic0: uint256(REPAY_T0),
            matchTopic1: true, topic1: uint256(uint160(USDC)), winnerTopic: 3, minValue: 2e6
        });
        vm.startPrank(owner);
        IERC20(USDC).approve(address(esc), 2.1e6);
        vm.recordLogs();
        uint256 id = esc.postGuardToken("Repay >= 2 USDC of my Aave debt when HF < 1.2", block.timestamp + 7 days, c, USDC, 2.1e6, owner, POOL, 1.2e18);
        vm.stopPrank();
        _pipe(vm.getRecordedLogs());
        assertEq(rx.topic2Of(id), uint256(uint160(owner)));

        // healthy: nobody can arm
        vm.expectRevert(abi.encodeWithSelector(HandshakeEscrow.HealthyPosition.selector, hf0, 1.2e18));
        esc.arm(id);

        // the position gets risky: borrow up to ~95% of what the pool still allows
        (,, uint256 avail,,,) = IAavePool(POOL).getUserAccountData(owner); // USD, 8 decimals; USDC ~ $1
        vm.prank(owner);
        IAavePool(POOL).borrow(USDC, avail * 95 / 100 / 100, 2, 0, owner);
        uint256 hf1 = _hf(owner);
        console2.log("owner HF after borrowing near the limit", hf1);
        assertLt(hf1, 1.2e18);
        assertGt(hf1, 1e18);

        // negative first: a repay for someone else's position is ignored, even while the guard is armed
        _openPosition(other, 0.003 ether, 3e6);
        vm.prank(rescuer);
        esc.arm(id);
        Vm.Log memory lo = _repayLog(_repayFrom(rescuer, other, 2.5e6));
        assertEq(address(uint160(uint256(lo.topics[2]))), other);
        Vm.Log[] memory one = new Vm.Log[](1);
        one[0] = lo;
        _pipe(one);
        assertEq(sys.payloadCount(), 0, "a repay on another position must not trigger a payout");

        // (b) a different address repays 2.5 USDC on behalf of the owner
        uint256 rescuerBefore = IERC20(USDC).balanceOf(rescuer);
        Vm.Log[] memory logs = _repayFrom(rescuer, owner, 2.5e6);
        uint256 hf2 = _hf(owner);
        console2.log("owner HF after the rescue repay", hf2);
        assertGt(hf2, hf1);

        // (c) the real Repay event fields are exactly what the guard filters on
        Vm.Log memory l = _repayLog(logs);
        assertEq(address(uint160(uint256(l.topics[1]))), USDC, "topic1 = reserve");
        assertEq(address(uint160(uint256(l.topics[2]))), owner, "topic2 = user (onBehalfOf)");
        assertEq(address(uint160(uint256(l.topics[3]))), rescuer, "topic3 = repayer (msg.sender)");
        (uint256 amount, bool useATokens) = abi.decode(l.data, (uint256, bool));
        assertEq(amount, 2.5e6, "data word 0 = amount repaid");
        assertFalse(useATokens);

        // (d) the reactive side sends one callback, the escrow pays the repayer
        _pipe(logs);
        assertEq(sys.payloadCount(), 1);
        _deliverCallbacks();
        (,,, HandshakeEscrow.Status st,, address winner,) = esc.bounties(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid));
        assertEq(winner, rescuer);
        // the repay was funded by deal() inside _repayFrom, so the rescuer ends at its starting balance + the bounty
        assertEq(IERC20(USDC).balanceOf(rescuer), rescuerBefore + 2.1e6);
        console2.log("rescuer paid (USDC units)", IERC20(USDC).balanceOf(rescuer) - rescuerBefore);
    }

    /// The owner repaying their own debt never pays the owner's own bounty, and a healthy-position repay (unarmed) does not pay.
    function test_fork_selfRepayAndUnarmedRepayDoNotPay() public {
        _openPosition(owner, 0.003 ether, 2e6);
        deal(USDC, owner, 10e6);
        HandshakeEscrow.Condition memory c = HandshakeEscrow.Condition({
            chainId: BASE, emitter: POOL, topic0: uint256(REPAY_T0),
            matchTopic1: true, topic1: uint256(uint160(USDC)), winnerTopic: 3, minValue: 0.5e6
        });
        vm.startPrank(owner);
        IERC20(USDC).approve(address(esc), 1e6);
        vm.recordLogs();
        uint256 id = esc.postGuardToken("guard", block.timestamp + 1 days, c, USDC, 1e6, owner, POOL, 1.2e18);
        vm.stopPrank();
        _pipe(vm.getRecordedLogs());

        _pipe(_repayFrom(owner, owner, 0.6e6)); // own repay: filtered on Reactive
        assertEq(sys.payloadCount(), 0);

        _pipe(_repayFrom(rescuer, owner, 0.6e6)); // healthy position, never armed: callback sent, escrow refuses
        assertEq(sys.payloadCount(), 1);
        vm.recordLogs();
        _deliverCallbacks();
        (,,, HandshakeEscrow.Status st,,,) = esc.bounties(id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Open));
        assertEq(IERC20(USDC).balanceOf(address(esc.vault())), 1e6);
    }
}
