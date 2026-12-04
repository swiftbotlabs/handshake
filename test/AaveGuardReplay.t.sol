// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm, console2 } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { HandshakeEscrow } from "../src/HandshakeEscrow.sol";
import { HandshakeReactive } from "../src/HandshakeReactive.sol";
import { MockSystem } from "./Handshake.t.sol";

interface IReplayPool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf) external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf) external returns (uint256);
    function liquidationCall(address collateralAsset, address debtAsset, address user, uint256 debtToCover, bool receiveAToken) external;
    function getUserAccountData(address user)
        external
        view
        returns (uint256 totalCollateralBase, uint256 totalDebtBase, uint256 availableBorrowsBase, uint256 currentLiquidationThreshold, uint256 ltv, uint256 healthFactor);
    function getReserveAToken(address asset) external view returns (address);
    function getReserveVariableDebtToken(address asset) external view returns (address);
    function ADDRESSES_PROVIDER() external view returns (address);
}

interface IReplayProvider {
    function getPriceOracle() external view returns (address);
}

interface IReplayOracle {
    function getAssetPrice(address asset) external view returns (uint256);
}

interface IReplayERC20 {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// REPLAY of a real ETH drop on Base (Aave v3 oracle, WETH): 20 Nov 2026, block 59972950 ($1,756.86, 14:29:25Z) to block
/// 60059650 ($1,580.99, 19:18:25Z), -10.0% in 4 h 49 min. Positions are opened on the real Aave v3 Pool at the peak block,
/// then the fork is rolled FORWARD block by block through the drop (vm.rollFork). The Aave Pool, its WETH/USDC a- and debt
/// tokens, USDC, WETH and our contracts are persistent across the rolls (their state carries over, interest accrues), while the
/// price oracle and its Chainlink feeds are NOT persistent, so every checkpoint reads the price Aave really used at that block.
///   forge test --match-contract AaveGuardReplayTest --fork-url https://base-rpc.publicnode.com -vv
/// (needs an archive Base RPC; any fork block works, the test rolls to the peak itself). Skipped when not on a Base fork.
contract AaveGuardReplayTest is Test {
    address constant POOL = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068; // Reactive callback proxy on Base
    address constant SYS = 0x8888888888888888888888888888888888888888;
    uint256 constant BASE = 8453;
    bytes32 constant REPAY_T0 = keccak256("Repay(address,address,address,uint256,bool)");

    uint256 constant PEAK = 59972950; // oracle WETH $1,756.86214363, 2026-11-20T14:29:25Z
    uint256 constant TROUGH = 60059650; // oracle WETH $1,580.98606524, 2026-11-20T19:18:25Z
    /// Chainlink ETH/USD aggregator behind the Aave oracle's WETH source (0x9dA00D23...dfCc8) on Base
    address constant AGG = 0xD772F6D9b7A35cb96fDdFE569964ab1C05017BF9;
    bytes32 constant ANSWER_T0 = keccak256("AnswerUpdated(int256,uint256,uint256)");
    uint256 constant CALLBACK_GAS = 400_000; // HandshakeReactive.CALLBACK_GAS: the gas limit every callback is requested with
    uint256 constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    MockSystem sys;
    HandshakeReactive rx;
    HandshakeEscrow esc;
    address oracle;
    uint256 delivered;

    // A: HF 1.33, guard line 1.25 (the guarded position)       E: HF 1.40, guard line 1.25 (never crosses in this window)
    // C: HF 1.10, guard line 1.05 (aggressive, guarded)       D: C's unguarded twin (same HF 1.10, no guard)
    address ownerA = makeAddr("owner-A-1.33");
    address ownerE = makeAddr("owner-E-1.40");
    address ownerC = makeAddr("owner-C-1.10-guarded");
    address ownerD = makeAddr("owner-D-1.10-unguarded");
    // F: HF 1.33, guard line 1.25 with a SELF-EXECUTING repay (guard v2): no rescuer needed, the bounty stays as the fallback
    address ownerF = makeAddr("owner-F-1.33-auto");
    address rescuer = makeAddr("rescuer");
    address liquidator = makeAddr("liquidator");

    struct G {
        uint256 id;
        address owner;
        uint256 line;
        uint256 repay;
        uint256 rescuedAt; // block
    }

    function setUp() public {
        if (block.chainid != BASE) {
            vm.skip(true);
            return;
        }
        vm.rollFork(PEAK);
        oracle = IReplayProvider(IReplayPool(POOL).ADDRESSES_PROVIDER()).getPriceOracle();
        MockSystem impl = new MockSystem();
        vm.etch(SYS, address(impl).code);
        sys = MockSystem(payable(SYS));
        rx = new HandshakeReactive();
        esc = new HandshakeEscrow(IPayable(payable(PROXY)), address(rx), 1, 0, address(0), 0);
        rx.linkEscrow(BASE, address(esc));
        // state that must survive the rolls: Aave's books for our positions, the tokens, and our own contracts
        vm.makePersistent(POOL, USDC, WETH);
        vm.makePersistent(IReplayPool(POOL).getReserveAToken(WETH), IReplayPool(POOL).getReserveVariableDebtToken(USDC));
        vm.makePersistent(IReplayPool(POOL).getReserveAToken(USDC), IReplayPool(POOL).getReserveVariableDebtToken(WETH));
        vm.makePersistent(address(rx), address(esc), address(esc.vault()));
        vm.makePersistent(SYS);
    }

    // ---------------------------------------------------------------- helpers

    function _hf(address who) internal view returns (uint256 hf) {
        (,,,,, hf) = IReplayPool(POOL).getUserAccountData(who);
    }

    function _ethPrice() internal view returns (uint256) {
        return IReplayOracle(oracle).getAssetPrice(WETH);
    }

    /// 1 WETH collateral, USDC debt sized so the position starts at `targetHf` (1e18 = 1.0) at the current block.
    function _open(address who, uint256 targetHf) internal returns (uint256 borrowed) {
        deal(WETH, who, 1 ether);
        vm.startPrank(who);
        IReplayERC20(WETH).approve(POOL, 1 ether);
        IReplayPool(POOL).supply(WETH, 1 ether, who, 0);
        (uint256 coll,,, uint256 lt,,) = IReplayPool(POOL).getUserAccountData(who);
        uint256 debtBase = coll * lt * 1e18 / 1e4 / targetHf; // base currency, 8 decimals
        borrowed = debtBase * 1e6 / IReplayOracle(oracle).getAssetPrice(USDC);
        IReplayPool(POOL).borrow(USDC, borrowed, 2, 0, who);
        vm.stopPrank();
    }

    function _post(address who, uint256 line, uint256 repay) internal returns (uint256 id) {
        uint256 bounty = repay * 102 / 100; // repay back + a 2% tip
        deal(USDC, who, IReplayERC20(USDC).balanceOf(who) + bounty);
        HandshakeEscrow.Condition memory c = HandshakeEscrow.Condition({
            chainId: BASE, emitter: POOL, topic0: uint256(REPAY_T0),
            matchTopic1: true, topic1: uint256(uint160(USDC)), winnerTopic: 3, minValue: repay
        });
        vm.startPrank(who);
        IReplayERC20(USDC).approve(address(esc), bounty);
        vm.recordLogs();
        id = esc.postGuardToken("guard", block.timestamp + 7 days, c, USDC, bounty, who, POOL, line);
        vm.stopPrank();
        _pipe(vm.getRecordedLogs());
    }

    function _pipe(Vm.Log[] memory logs) internal {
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
            r.txHash = uint256(keccak256(abi.encode(block.number, i, l.data)));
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
            uint256 g0 = gasleft();
            (bool ok,) = address(esc).call{ gas: CALLBACK_GAS }(p);
            uint256 used = g0 - gasleft();
            require(ok, "callback reverted");
            console2.log("    callback delivered with the watcher's gas limit; gas used (incl. call overhead)", used);
            _pipe(vm.getRecordedLogs());
        }
    }

    /// What script/rescuer.sh does, in Solidity: HF under the line -> arm, repay the guard's minimum on the owner's behalf;
    /// then the Repay log goes through the reactive contract and its callback pays. Returns true if it acted and got paid.
    function _rescueIfUnderLine(G storage g) internal returns (bool) {
        if (g.rescuedAt != 0) return false;
        (,, uint256 line,) = esc.guards(g.id);
        if (_hf(g.owner) >= line) return false;
        vm.prank(rescuer);
        uint256 armedHf = esc.arm(g.id); // reverts with HealthyPosition if the escrow disagrees
        assertLt(armedHf, line);
        deal(USDC, rescuer, IReplayERC20(USDC).balanceOf(rescuer) + g.repay);
        uint256 before = IReplayERC20(USDC).balanceOf(rescuer);
        vm.startPrank(rescuer);
        IReplayERC20(USDC).approve(POOL, g.repay);
        vm.recordLogs();
        IReplayPool(POOL).repay(USDC, g.repay, 2, g.owner);
        vm.stopPrank();
        _pipe(vm.getRecordedLogs());
        _deliverCallbacks();
        (,,, HandshakeEscrow.Status st,, address winner,) = esc.bounties(g.id);
        assertEq(uint8(st), uint8(HandshakeEscrow.Status.Paid), "guard not paid");
        assertEq(winner, rescuer);
        uint256 got = IReplayERC20(USDC).balanceOf(rescuer) + g.repay - before; // repaid g.repay, received the bounty
        assertEq(got, g.repay * 102 / 100);
        g.rescuedAt = block.number;
        console2.log("  RESCUE at block", block.number);
        console2.log("    guard id / HF when armed (1e18) / HF after repay", g.id, armedHf, _hf(g.owner));
        console2.log("    rescuer repaid / received (USDC units)", g.repay, got);
        return true;
    }

    /// The REAL AnswerUpdated logs the Chainlink aggregator emitted in (sPrev, to_], read from the archive RPC, go through the
    /// reactive contract one by one, each at its own time (Base made 0.2 s blocks here), and only while the watcher's feed
    /// subscription is live (the event cap may pause it). When a log makes the watcher request autoRepay, the fork is rolled
    /// to that log's block and the callback is delivered there, as Reactive would deliver it seconds later.
    function _feedLogs(uint256 to_) internal {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = ANSWER_T0;
        Vm.EthGetLogs[] memory logs = vm.eth_getLogs(sPrev + 1, to_, AGG, topics);
        uint256 baseTs = block.timestamp;
        uint256 baseBlock = block.number;
        for (uint256 i; i < logs.length; ++i) {
            if (!sys.isLive(BASE, AGG, uint256(ANSWER_T0), REACTIVE_IGNORE)) {
                if (rx.triggerOf(gF.id) == 0) break; // F's repay ran: the watcher unsubscribed the feed, nothing more is delivered
                ++sFeedMissed; // paused by the event cap: Reactive would not deliver it
                continue;
            }
            IReactive.LogRecord memory r;
            r.chainId = BASE;
            r.contractAddress = logs[i].emitter;
            r.opCode = logs[i].topics.length;
            r.topic0 = uint256(logs[i].topics[0]);
            r.topic1 = uint256(logs[i].topics[1]);
            r.topic2 = uint256(logs[i].topics[2]);
            r.data = logs[i].data;
            r.txHash = uint256(logs[i].transactionHash);
            r.blockNumber = logs[i].blockNumber;
            vm.warp(baseTs + (logs[i].blockNumber - baseBlock) / 5);
            uint256 req = sys.payloadCount();
            vm.prank(SYS);
            rx.react(r);
            ++sFeedLogs;
            if (sys.payloadCount() == req) continue;
            vm.rollFork(logs[i].blockNumber);
            baseTs = block.timestamp;
            baseBlock = block.number;
            uint256 hfF = _hf(ownerF);
            console2.log("  feed: AnswerUpdated at block / price (8 dec): autoRepay requested", logs[i].blockNumber, uint256(int256(r.topic1)));
            console2.log("    Aave oracle WETH at that block / F HF", _ethPrice(), hfF);
            _deliverCallbacks();
            (uint256 autoLeft,,) = esc.autoRepays(gF.id);
            if (autoLeft != 0) {
                console2.log("    escrow refused it: healthy (Aave still reads the previous price)");
            } else if (sFAutoAt == 0) {
                sFAutoAt = block.number;
                console2.log("  F AUTO-REPAID at block", block.number);
                console2.log("    HF before / after, USDC repaid by the escrow", hfF, _hf(ownerF), gF.repay);
            }
        }
    }

    /// Every 3,000 blocks (10 min at 0.2 s) from the peak to the trough, plus each oracle update that crossed a line or 1.0
    /// and the block just before it (found by bisecting AaveOracle.getAssetPrice(WETH) on 4 Dec 2026):
    ///   59989037: $1,680.3691 -> $1,675.2102 (C crosses 1.05)   59999692: $1,653.25 -> $1,650.71 (A crosses 1.25)
    ///   60058672: $1,598.97 -> $1,595.9927 (D falls under 1.0: liquidatable)
    function _checkpoints() internal pure returns (uint256[] memory b) {
        b = new uint256[](35);
        b[0] = 59975950;
        b[1] = 59978950;
        b[2] = 59981950;
        b[3] = 59984950;
        b[4] = 59987950;
        b[5] = 59989036;
        b[6] = 59989037;
        b[7] = 59990950;
        b[8] = 59993950;
        b[9] = 59996950;
        b[10] = 59999691;
        b[11] = 59999692;
        b[12] = 59999950;
        b[13] = 60002950;
        b[14] = 60005950;
        b[15] = 60008950;
        b[16] = 60011950;
        b[17] = 60014950;
        b[18] = 60017950;
        b[19] = 60020950;
        b[20] = 60023950;
        b[21] = 60026950;
        b[22] = 60029950;
        b[23] = 60032950;
        b[24] = 60035950;
        b[25] = 60038950;
        b[26] = 60041950;
        b[27] = 60044950;
        b[28] = 60047950;
        b[29] = 60050950;
        b[30] = 60053950;
        b[31] = 60056950;
        b[32] = 60058671;
        b[33] = 60058672;
        b[34] = 60059650;
    }

    /// D is really liquidatable: a liquidator repays D's debt (Aave caps how much) and takes WETH at Aave's bonus.
    function _liquidateD() internal {
        (, uint256 dDebtBase,,,,) = IReplayPool(POOL).getUserAccountData(ownerD);
        uint256 funds = dDebtBase * 1e6 / IReplayOracle(oracle).getAssetPrice(USDC) + 1e6;
        deal(USDC, liquidator, funds);
        vm.startPrank(liquidator);
        IReplayERC20(USDC).approve(POOL, funds);
        IReplayPool(POOL).liquidationCall(WETH, USDC, ownerD, type(uint256).max, false); // Aave caps it (close factor, dust rules)
        vm.stopPrank();
        uint256 cover = funds - IReplayERC20(USDC).balanceOf(liquidator);
        assertGt(cover, 0);
        uint256 seized = IReplayERC20(WETH).balanceOf(liquidator);
        uint256 seizedUsd = seized * _ethPrice() / 1e18; // 8 dec
        uint256 coverUsd = cover * IReplayOracle(oracle).getAssetPrice(USDC) / 1e6;
        console2.log("D liquidated: USDC covered / WETH seized (wei)", cover, seized);
        console2.log("  value seized vs debt covered (USD 8 dec)", seizedUsd, coverUsd);
        assertGt(seizedUsd, coverUsd * 104 / 100, "liquidator took a bonus");
    }

    uint256 sMinHfE;
    uint256 sDLiq;
    uint256 sPrev;
    uint256 sFeedLogs;
    uint256 sFAutoAt;
    uint256 sFeedMissed;

    /// One checkpoint: roll forward, print the state, run the real feed logs since the last checkpoint through the watcher
    /// (F's self-executing repay), then the rescuer (A, C, and F's fallback bounty), then check D for liquidation.
    function _step(uint256 b) internal {
        _feedLogs(b);
        sPrev = b;
        vm.rollFork(b);
        console2.log("block", b, "ts", block.timestamp);
        console2.log("  WETH price (8 dec) / HF A / HF E", _ethPrice(), _hf(ownerA), _hf(ownerE));
        console2.log("  HF C (guarded 1.10) / HF D (unguarded 1.10)", _hf(ownerC), _hf(ownerD));
        console2.log("  HF F (self-executing 1.33)", _hf(ownerF));
        _rescueIfUnderLine(gA);
        _rescueIfUnderLine(gC);
        // F: nobody runs a rescuer for it here, so only the self-executing repay can act (its bounty stays open as the fallback;
        // a rescuer watching at block 59999692 would have been paid first, as for A)
        if (_hf(ownerE) < sMinHfE) sMinHfE = _hf(ownerE);
        if (sDLiq == 0 && _hf(ownerD) < 1e18) {
            sDLiq = b;
            console2.log("  D LIQUIDATABLE at block", b, "HF", _hf(ownerD));
            _liquidateD();
        }
    }

    // ---------------------------------------------------------------- the replay

    function test_replay_20Nov2026EthDrop() public {
        G storage a = gA;
        G storage e = gE;
        G storage c = gC;
        console2.log("PEAK block", block.number, "timestamp", block.timestamp);
        uint256 p0 = _ethPrice();
        console2.log("  Aave oracle WETH (8 dec)", p0);
        assertEq(p0, 175686214363, "price at the peak block (read 4 Dec 2026)");

        uint256 debtA = _open(ownerA, 1.33e18);
        uint256 debtE = _open(ownerE, 1.40e18);
        uint256 debtC = _open(ownerC, 1.10e18);
        _open(ownerD, 1.10e18);
        console2.log("  HF A / E / C / D", _hf(ownerA), _hf(ownerE), _hf(ownerC));
        // each guard pays back a repay of 30% (A, E) or 35% (C) of the debt + 2%
        a.owner = ownerA; a.line = 1.25e18; a.repay = debtA * 30 / 100; a.id = _post(ownerA, a.line, a.repay);
        e.owner = ownerE; e.line = 1.25e18; e.repay = debtE * 30 / 100; e.id = _post(ownerE, e.line, e.repay);
        c.owner = ownerC; c.line = 1.05e18; c.repay = debtC * 35 / 100; c.id = _post(ownerC, c.line, c.repay);
        // F: same terms as A, plus a pre-funded repay of 30% of its debt, triggered by the feed at the price where HF ~ 1.25
        uint256 debtF = _open(ownerF, 1.33e18);
        G storage f = gF;
        f.owner = ownerF; f.line = 1.25e18; f.repay = debtF * 30 / 100; f.id = _post(ownerF, f.line, f.repay);
        int256 trigger = int256(p0 * 1.25e18 / _hf(ownerF));
        deal(USDC, ownerF, IReplayERC20(USDC).balanceOf(ownerF) + f.repay);
        vm.startPrank(ownerF);
        IReplayERC20(USDC).approve(address(esc), f.repay);
        vm.recordLogs();
        esc.setAutoRepay(f.id, f.repay, AGG, trigger);
        vm.stopPrank();
        _pipe(vm.getRecordedLogs());
        console2.log("  F auto-repay: amount (USDC units) / trigger price (8 dec)", f.repay, uint256(trigger));
        // a watcher serving price-triggered repays needs a cap above the feed's rate (~35 updates/h in this drop)
        rx.setEventCap(60, 1 hours);
        vm.expectRevert(abi.encodeWithSelector(HandshakeEscrow.HealthyPosition.selector, _hf(ownerA), 1.25e18));
        esc.arm(a.id);

        uint256[] memory cps = _checkpoints();
        sMinHfE = type(uint256).max;
        sPrev = PEAK;
        for (uint256 i; i < cps.length; ++i) _step(cps[i]);
        uint256 minHfE = sMinHfE;
        uint256 dLiquidatableAt = sDLiq;
        uint256 feedLogs = sFeedLogs;
        uint256 fAutoAt = sFAutoAt;

        // A: the line was crossed during the drop (exactly at the oracle update of block 59999692), the rescuer was paid
        assertEq(a.rescuedAt, 59999692, "A rescued at the oracle update that crossed 1.25");
        assertGt(_hf(ownerA), 1.25e18, "A back above its line after the rescue");
        // E (HF 1.40): this drop never took it under 1.25, so nobody could arm it (said plainly in the evidence)
        assertGe(minHfE, 1.25e18, "E crossed after all: update the evidence");
        vm.expectRevert();
        esc.arm(e.id);
        // C was rescued long before its unguarded twin D became liquidatable, and stays above 1 at the trough
        assertEq(c.rescuedAt, 59989037, "C rescued at the oracle update that crossed 1.05");
        assertEq(dLiquidatableAt, 60058672, "D liquidatable from the oracle update of block 60058672");
        assertGt(dLiquidatableAt, c.rescuedAt, "D liquidatable before C's rescue");
        assertGt(_hf(ownerC), 1e18);
        console2.log("TROUGH: HF A / E / C", _hf(ownerA), _hf(ownerE), _hf(ownerC));
        console2.log("TROUGH: HF D after its liquidation (max = no debt left)", _hf(ownerD));

        // F repaid itself at the oracle update that crossed its line, from the real feed log; no rescuer was needed
        console2.log("real AnswerUpdated logs piped through react()", feedLogs);
        console2.log("feed logs not delivered (subscription paused by the cap)", sFeedMissed);
        assertGt(feedLogs, 50, "the feed logs were read");
        console2.log("feed logs not delivered (subscription paused by the cap)", sFeedMissed);
        assertEq(sFeedMissed, 0, "the feed subscription stayed live");
        console2.log("F auto-repaid at block", fAutoAt);
        // the update that crossed (feed block 59999537) reached Aave's source only at 59999692, so that request was refused as
        // "healthy"; the next feed update under the trigger, at 60000586, repaid
        assertEq(fAutoAt, 60000586, "F repaid itself at the next feed update after Aave saw the crossing");
        assertEq(f.rescuedAt, 0, "the bounty fallback was not needed");
        assertGt(_hf(ownerF), 1.25e18);
        (,,, HandshakeEscrow.Status fst,,,) = esc.bounties(f.id);
        assertEq(uint8(fst), uint8(HandshakeEscrow.Status.Open), "F's bounty is still open as the fallback");
        console2.log("TROUGH: HF F", _hf(ownerF));
        // the escrow's books: every guard either paid or still fully funded
        assertEq(IReplayERC20(USDC).balanceOf(address(esc.vault())), esc.openTotalOf(USDC));
    }

    G gA;
    G gE;
    G gC;
    G gF;
}
