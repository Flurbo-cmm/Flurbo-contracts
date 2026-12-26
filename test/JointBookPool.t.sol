// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredCost as F} from "../src/FactoredCost.sol";
import {FactoredQuote as Q} from "../src/FactoredQuote.sol";
import {HybridPilotResolver as R} from "../src/HybridPilotResolver.sol";
import {JointBookMath as M} from "../src/JointBookMath.sol";
import {JointBookPool} from "../src/JointBookPool.sol";
import {JointPricer} from "../src/JointPricer.sol";
import {LsPilotPool} from "../src/LsPilotPool.sol";
import {LsPricer} from "../src/LsPricer.sol";
import {JointBookPlay} from "./helpers/JointBookPlay.sol";
import {JointVm} from "./helpers/JointBookTestBase.sol";
import {MockCollateral} from "./helpers/MockCollateral.sol";

contract JointBookPoolTest is JointBookPlay {
    uint128 private constant ALL = type(uint128).max;
    uint256 private constant CENT = 10_000;
    uint256 private constant RETAIL = 1;
    uint256 private constant INFORMED = 2;
    uint256 private constant ONE = 3;
    uint256 private constant TWO = 4;

    function setUp() public {
        prepare();
        pool = workedPool();
        enroll(RETAIL, 1000e6);
        enroll(INFORMED, 1000e6);
        enroll(ONE, 1000e6);
        enroll(TWO, 1000e6);
    }

    // ---- the worked example ----

    function testWorkedExample() public {
        assert(within(pool.requiredFunding(), 299_573_227, 2));
        nearPercent(1, 2, 6000);
        nearPercent(2, 2, 5000);
        nearPercent(4, 2, 4000);
        nearPercent(3, 8, 4000);
        deposit(wallet(ONE), 53_800_000);
        deposit(wallet(TWO), 55_250_000);
        JointBookPool.Fill memory first = signed(order(ONE, 3, 8, false, 420, 60e6), ONE, 60e6);
        JointBookPool.Fill memory second = signed(order(TWO, 3, 8, false, 435, 50e6), TWO, 32_400_000);

        uint128 paid = tradeAs(wallet(RETAIL), take(3, 8, true, 100e6), two(first, second));
        assert(within(paid, 42_530_000, CENT));
        nearPercent(3, 8, 4184);
        nearPercent(1, 2, 6122);
        nearPercent(2, 2, 5153);
        nearPercent(4, 2, 4054);

        JointBookPool.Fill memory third = signed(order(ONE, 2, 2, false, 525, 40e6), ONE, 40e6);
        paid = tradeAs(wallet(INFORMED), take(2, 2, true, 67_500_000), one(third));
        assert(within(paid, 36_610_000, CENT));
        nearPercent(2, 2, 5833);
        nearPercent(3, 8, 4736);
        nearPercent(1, 2, 6402);
        nearPercent(4, 2, 4272);
        checkWorkedProfits();
    }

    function checkWorkedProfits() private view {
        // A, B, C from the lowest bit. In cents: retail, informed, maker one, maker two, house.
        int16[5][4] memory rows = [
            [int16(-4253), -3661, 4620, 1409, 1884],
            [int16(-4253), -3661, 4620, 1409, 1884],
            [int16(-4253), 3089, 620, 1409, -866],
            [int16(5747), 3089, -5380, -1831, -1626]
        ];
        for (uint256 x; x < 8; ++x) {
            int256 sum;
            for (uint256 p = RETAIL; p <= TWO; ++p) {
                int256 profit = accountIn(pool, wallet(p), x) - int256(1000e6 - token.balanceOf(wallet(p)));
                assert(near(profit, int256(rows[x & 3][p - 1]) * 1e4));
                sum += profit;
            }
            // What the others gain, the house pays.
            assert(near(-sum, int256(rows[x & 3][4]) * 1e4));
        }
    }

    function testHouseAloneCostsMore() public {
        assert(within(tradeAs(wallet(RETAIL), take(3, 8, true, 100e6), none()), 54_220_000, CENT));
    }

    /// @dev Maker Two's offer at 0.435 falls asleep on a claim nobody traded, because the news moved the table.
    function testNewsPutsQuotesOnLinkedClaimsToSleep() public {
        deposit(wallet(TWO), 100e6);
        JointBookPool.Order memory o = order(TWO, 3, 8, false, 435, 50e6);
        tradeAs(wallet(INFORMED), take(2, 2, true, 35e6), none());
        expectSkip(signed(o, TWO, 10e6), JointBookPool.Skip.Asleep);
    }

    function testMakerMovesTheNumber() public {
        deposit(wallet(ONE), 60e6);
        uint128 paid = tradeAs(wallet(ONE), inside(3, 8, true, 25_100_000), none());
        assert(within(paid, 11_240_000, CENT));
        nearPercent(3, 8, 4615);
        nearPercent(1, 2, 6410);
        nearPercent(2, 2, 5512);

        pool = workedPool();
        enroll(ONE, 0);
        token.mint(wallet(ONE), 1000e6);
        pool.setMaker(wallet(ONE), true);
        deposit(wallet(ONE), 60e6);
        paid = tradeAs(wallet(ONE), inside(3, 8, true, 32_540_000), none());
        assert(within(paid, 14_310_000, CENT));
        nearPercent(3, 8, 4800);
    }

    /// @dev Stopping a hair short of the limit leaves the rest asleep. One step further wakes it.
    function testRestOfAnArrivingOrderEndsAwake() public {
        for (uint128 i; i < 2; ++i) {
            pool = workedPool();
            enroll(ONE, 0);
            enroll(RETAIL, 0);
            pool.setMaker(wallet(ONE), true);
            deposit(wallet(ONE), 60e6);
            // 100 ln(0.48 * 0.6 / (0.52 * 0.4)) shares put the number at 48 percent: 32.542240.
            tradeAs(wallet(ONE), inside(3, 8, true, i == 0 ? 32_542_238 : 32_542_243), none());
            JointBookPool.Fill memory rest = signed(order(ONE, 3, 8, true, 480, 27e6), ONE, 1e6);
            if (i == 0) expectSkip(rest, JointBookPool.Skip.Asleep);
            else expectFill(rest);
        }
    }

    // ---- random runs ----

    function testFuzzConservation(uint256 seed) public {
        start(seed);
        checkBalances();
        uint256 steps = 1 + rand(14);
        for (uint256 i; i < steps; ++i) if (step()) checkBalances();
        settle();
    }

    function testFuzzEventsRebuildAccounts(uint256 seed) public {
        start(seed);
        checkRebuilt();
        uint256 steps = 1 + rand(14);
        for (uint256 i; i < steps; ++i) if (step()) checkRebuilt();
    }

    /// @dev Otherwise the random runs could pass by filling nothing.
    function testRandomRunsFillSignedOrdersFirstHalf() public {
        checkRunsFill(0, 13);
    }

    function testRandomRunsFillSignedOrdersSecondHalf() public {
        checkRunsFill(13, 25);
    }

    function checkRunsFill(uint256 from, uint256 to) private {
        uint256 fills;
        uint256 house;
        uint256 accepted;
        uint256[8] memory reasons;
        for (uint256 run = from; run < to; ++run) {
            start(run);
            for (uint256 i; i < 14; ++i) step();
            fills += makerFills;
            house += houseTrades;
            accepted += trades;
            for (uint256 r; r < 8; ++r) reasons[r] += skipped[r];
        }
        assert(accepted > 75 && fills > 30 && house > 50);
        for (uint256 r = 1; r < 8; ++r) assert(reasons[r] > 0);
    }

    function testEventsRebuildAccounts() public {
        start(4242);
        uint256 rounds;
        while (makerFills < 11) {
            assert(++rounds < 400);
            if (step()) checkRebuilt();
        }
        checkBalances();
        settle();
    }

    /// @dev Three hundred books of random orders. For every order the pool let through, and for the house on both
    /// sides, the published table itself says that a taker gains nothing on average. A basket that gains nothing on
    /// average cannot gain in every outcome. Five parts of sixty books, because one test may use only so much gas.
    function testNoSureProfitPart1() public {
        checkNoSureProfit(0);
    }

    function testNoSureProfitPart2() public {
        checkNoSureProfit(60);
    }

    function testNoSureProfitPart3() public {
        checkNoSureProfit(120);
    }

    function testNoSureProfitPart4() public {
        checkNoSureProfit(180);
    }

    function testNoSureProfitPart5() public {
        checkNoSureProfit(240);
    }

    function checkNoSureProfit(uint256 from) private {
        uint256 passed;
        uint256 stopped;
        for (uint256 b = from; b < from + 60; ++b) {
            if (b % 20 == 0) {
                start(9000 + b);
                pool.setMaker(wallet(APPROVED), true);
                deposit(wallet(3), 5000e6);
            }
            (JointBookPool.Take memory t, ) = randomTrade();
            t.pull = 100e6;
            t.push = 0;
            (uint256 p, uint256 s) = attack(t);
            passed += p;
            stopped += s;
        }
        assert(passed > 20 && stopped > 20);
    }

    function attack(JointBookPool.Take memory t) private returns (uint256 passed, uint256 stopped) {
        uint8 mask = t.mask;
        bool takerBuys = t.isBuy;
        if (mask & 1 == 1) {
            mask ^= uint8((uint256(1) << (uint256(1) << popcount(t.scope))) - 1);
            takerBuys = !takerBuys;
        }
        t.quantity = 1e6;
        for (uint256 i; i < 3; ++i) {
            uint256 chance = chanceOf(pool.houseTables(), 100e6, QUESTIONS, t.scope, mask);
            uint16 price = uint16(1 + rand(999));
            if (hits(t, mask, takerBuys, price)) {
                passed++;
                assert(takerBuys ? uint256(price) * 1e15 >= chance : uint256(price) * 1e15 <= chance);
            } else {
                // The house filled it instead.
                stopped++;
            }
            checkHouseGivesNothingAway(t.scope, mask);
        }
    }

    function hits(JointBookPool.Take memory t, uint8 mask, bool takerBuys, uint16 price) private returns (bool) {
        JointBookPool.Order memory o = order(3, t.scope, mask, !takerBuys, price, 1e6);
        o.nonce = uint64(rand(1e12));
        uint256 before_ = makerFills;
        assert(attempt(wallet(1), abi.encodeCall(JointBookPool.trade, (t, one(signed(o, 3, 1e6))))));
        return makerFills > before_;
    }

    /// @dev Even without a fee the house never sells below the published chance and never buys above it.
    function checkHouseGivesNothingAway(uint32 scope, uint8 mask) private view {
        uint256 chance = chanceOf(pool.houseTables(), 100e6, QUESTIONS, scope, mask);
        (uint128 cost,) = pool.quoteHouse(scope, mask, true, 1e6, wallet(APPROVED));
        (uint128 got,) = pool.quoteHouse(scope, mask, false, 1e6, wallet(APPROVED));
        assert(uint256(cost) * 1e12 >= chance && uint256(got) * 1e12 <= chance);
    }

    /// @dev Buys every awake offer, sells to the house and back, in one account that started with nothing but cash.
    function testFuzzTakerCannotLockInAGain(uint256 seed) public {
        start(seed);
        address taker = wallet(APPROVED);
        deposit(wallet(3), 5000e6);
        deposit(taker, 5000e6);
        vm.getRecordedLogs();
        // One state of the table: fills first, then the house once.
        int256 worstBefore = pool.freeCash(taker);
        (uint32 scope, uint8 mask) = anyClaim();
        uint8 full = uint8((uint256(1) << (uint256(1) << popcount(scope))) - 1);
        if (mask & 1 == 1) mask = full ^ mask;
        (, uint256 upper) = pool.price(scope, mask);
        if (upper > 0.99e18) return;
        JointBookPool.Order memory o = order(3, scope, mask, false, uint16(upper / 1e15 + 1), 30e6);
        tradeAs(taker, inside(scope, mask, true, 30e6), one(signed(o, 3, 30e6)));
        tradeAs(taker, inside(scope, mask, false, 30e6), none());
        assert(pool.freeCash(taker) <= worstBefore);
    }

    // ---- orders ----

    function testSkipReasons() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Order memory good = order(ONE, 3, 8, false, 450, 20e6);
        JointBookPool.Order memory o = good;

        expectSkip(signed(o, TWO, 10e6), JointBookPool.Skip.Signature);
        JointBookPool.Fill memory cut = signed(o, ONE, 10e6);
        cut.signature = hex"1234";
        expectSkip(cut, JointBookPool.Skip.Signature);
        cut = signed(o, ONE, 10e6);
        cut.order.price = 451;
        expectSkip(cut, JointBookPool.Skip.Signature);

        o = order(ONE, 3, 8, false, 450, 20e6);
        o.expiry = uint64(block.timestamp - 1);
        expectSkip(signed(o, ONE, 10e6), JointBookPool.Skip.Expired);

        o = order(ONE, 3, 8, false, 450, 20e6);
        o.round = 1;
        expectSkip(signed(o, ONE, 10e6), JointBookPool.Skip.Round);

        // Another claim, the same side as the taker, not in the stored form, and prices outside the scale.
        expectSkip(signed(order(ONE, 2, 2, false, 600, 20e6), ONE, 10e6), JointBookPool.Skip.Mismatch);
        expectSkip(signed(order(ONE, 3, 8, true, 300, 20e6), ONE, 10e6), JointBookPool.Skip.Mismatch);
        expectSkip(signed(order(ONE, 3, 7, true, 550, 20e6), ONE, 10e6), JointBookPool.Skip.Mismatch);
        expectSkip(signed(order(ONE, 3, 8, false, 1000, 20e6), ONE, 10e6), JointBookPool.Skip.Mismatch);
        expectSkip(signed(order(ONE, 3, 8, false, 0, 20e6), ONE, 10e6), JointBookPool.Skip.Mismatch);

        expectSkip(signed(order(ONE, 3, 8, false, 380, 20e6), ONE, 10e6), JointBookPool.Skip.Asleep);

        o = order(ONE, 3, 8, false, 700, 20e6);
        vm.prank(wallet(ONE));
        pool.cancel(o.nonce);
        expectSkip(signed(o, ONE, 10e6), JointBookPool.Skip.Used);
        expectSkip(signed(order(ONE, 3, 8, false, 701, 0), ONE, 10e6), JointBookPool.Skip.Used);

        expectSkip(signed(order(TWO, 3, 8, false, 702, 20e6), TWO, 10e6), JointBookPool.Skip.Cash);

        expectFill(signed(order(ONE, 3, 8, false, 650, 20e6), ONE, 10e6));
    }

    /// @dev An order at the very second of its expiry still counts, one second later it does not.
    function testExpiryIsInclusive() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Order memory o = order(ONE, 3, 8, false, 450, 20e6);
        vm.warp(o.expiry);
        expectFill(signed(o, ONE, 5e6));
        vm.warp(o.expiry + 1);
        expectSkip(signed(o, ONE, 5e6), JointBookPool.Skip.Expired);
    }

    function testOneBadOrderDoesNotStopTheNext() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory bad = signed(order(TWO, 3, 8, false, 410, 20e6), TWO, 10e6);
        JointBookPool.Fill memory good = signed(order(ONE, 3, 8, false, 420, 20e6), ONE, 10e6);
        uint128 paid = tradeAs(wallet(RETAIL), take(3, 8, true, 10e6), two(bad, good));
        assert(paid == 4_200_000);
    }

    /// @dev Somebody else took part of the order first: the rest of it is still used, the house fills the gap.
    function testTakesWhatIsLeftOfAnOrder() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Order memory o = order(ONE, 3, 8, false, 420, 20e6);
        tradeAs(wallet(INFORMED), take(3, 8, true, 15e6), one(signed(o, ONE, 15e6)));
        (uint128 rest,) = pool.quoteHouse(3, 8, true, 5e6, wallet(RETAIL));
        uint128 paid = tradeAs(wallet(RETAIL), take(3, 8, true, 10e6), one(signed(o, ONE, 10e6)));
        assert(paid == 2_100_000 + rest);
        assert(pool.used(wallet(ONE), o.nonce) == 20e6);
    }

    function testOrdersBeyondTheSizeAreNotTouched() public {
        deposit(wallet(ONE), 100e6);
        deposit(wallet(TWO), 100e6);
        JointBookPool.Fill memory first = signed(order(ONE, 3, 8, false, 420, 20e6), ONE, 20e6);
        JointBookPool.Fill memory second = signed(order(TWO, 3, 8, false, 435, 20e6), TWO, 20e6);
        assert(tradeAs(wallet(RETAIL), take(3, 8, true, 12e6), two(first, second)) == 5_040_000);
        assert(pool.used(wallet(ONE), first.order.nonce) == 12e6);
        assert(pool.used(wallet(TWO), second.order.nonce) == 0);
    }

    function testRefreshSharesOneCount() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Order memory old = order(ONE, 3, 8, false, 420, 20e6);
        JointBookPool.Order memory fresh = order(ONE, 3, 8, false, 420, 20e6);
        JointBookPool.Fill memory a = signed(old, ONE, 100e6);
        fresh.price = 425;
        fresh.expiry += 60;
        JointBookPool.Fill memory b = signed(fresh, ONE, 100e6);
        vm.recordLogs();
        tradeAs(wallet(RETAIL), take(3, 8, true, 50e6), two(a, b));
        (uint128 filled,,) = fillsIn(vm.getRecordedLogs());
        assert(filled == 20e6 && pool.used(wallet(ONE), old.nonce) == 20e6);
        // A bigger refreshed version adds only the difference.
        fresh = order(ONE, 3, 8, false, 600, 26e6);
        fresh.nonce = old.nonce;
        vm.recordLogs();
        tradeAs(wallet(RETAIL), take(3, 8, true, 50e6), one(signed(fresh, ONE, 50e6)));
        (filled,,) = fillsIn(vm.getRecordedLogs());
        assert(filled == 6e6 && pool.used(wallet(ONE), old.nonce) == 26e6);
    }

    function testWithdrawEndsOrders() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory f = signed(order(ONE, 3, 8, false, 450, 20e6), ONE, 1e6);
        expectFill(f);
        vm.prank(wallet(ONE));
        pool.withdraw(1);
        expectSkip(f, JointBookPool.Skip.Round);
        // The next round works again.
        expectFill(signed(order(ONE, 3, 8, false, 455, 20e6), ONE, 1e6));
    }

    function testCancelAll() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory f = signed(order(ONE, 3, 8, false, 450, 20e6), ONE, 1e6);
        vm.recordLogs();
        vm.prank(wallet(ONE));
        pool.cancelAll();
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        assert(logs.length == 1 && logs[0].topics[0] == JointBookPool.RoundEnded.selector);
        assert(address(uint160(uint256(logs[0].topics[1]))) == wallet(ONE));
        assert(abi.decode(logs[0].data, (uint64)) == 0);
        (, uint64 round,) = pool.accountOf(wallet(ONE));
        assert(round == 1);
        expectSkip(f, JointBookPool.Skip.Round);
    }

    function testCancel() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory gone = signed(order(ONE, 3, 8, false, 450, 20e6), ONE, 1e6);
        JointBookPool.Fill memory stays = signed(order(ONE, 3, 8, false, 460, 20e6), ONE, 1e6);
        // Nobody can cancel for somebody else.
        vm.prank(wallet(TWO));
        pool.cancel(gone.order.nonce);
        expectFill(gone);
        vm.prank(wallet(ONE));
        pool.cancel(gone.order.nonce);
        expectSkip(gone, JointBookPool.Skip.Used);
        expectFill(stays);
    }

    /// @dev Taking money out through a trade ends signed orders too. Trading inside the account does not.
    function testPushEndsOrders() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory f = signed(order(ONE, 3, 8, false, 480, 20e6), ONE, 1e6);
        tradeAs(wallet(ONE), inside(1, 2, true, 5e6), none());
        expectFill(f);
        tradeAs(wallet(ONE), take(1, 2, true, 1e6), none());
        expectFill(f);
        tradeAs(wallet(ONE), take(1, 2, false, 5e6), none());
        expectSkip(f, JointBookPool.Skip.Round);
    }

    function testNeverAboveLimit() public {
        deposit(wallet(ONE), 1000e6);
        token.mint(wallet(RETAIL), 10_000e6);
        for (uint16 i; i < 60; ++i) {
            seedWith(uint256(keccak256(abi.encode("limit", i))));
            bool isBuy = rand(2) == 0;
            uint128 quantity = uint128(1 + rand(30e6));
            JointBookPool.Take memory t = take(3, 8, isBuy, quantity);
            (uint256 lower, uint256 upper) = pool.price(3, 8);
            uint16 price = isBuy ? uint16(upper / 1e15 + 1 + rand(30)) : uint16(lower / 1e15 - rand(30));
            JointBookPool.Order memory o = order(ONE, 3, 8, !isBuy, price, uint128(1 + rand(20e6)));
            o.nonce = 50_000 + i;
            JointBookPool.Fill[] memory f = one(signed(o, ONE, ALL));
            // The first try sells nothing that is held, so it stays inside a funded account.
            t.pull = 100e6;
            t.push = 0;
            uint128 filled = o.quantity < quantity ? o.quantity : quantity;
            (uint128 rest,) = filled == quantity
                ? (uint128(0), uint128(0))
                : pool.quoteHouse(3, 8, isBuy, quantity - filled, wallet(RETAIL));
            uint256 raw = uint256(filled) * price;
            uint128 expected = uint128(isBuy ? (raw + 999) / 1000 : raw / 1000) + rest;
            t.limit = isBuy ? expected - 1 : expected + 1;
            assert(refused(wallet(RETAIL), abi.encodeCall(JointBookPool.trade, (t, f))) == JointBookPool.LimitNotMet.selector);
            t.limit = expected;
            vm.recordLogs();
            assert(tradeAs(wallet(RETAIL), t, f) == expected);
            (uint128 shares, uint128 money, uint16 at) = fillsIn(vm.getRecordedLogs());
            assert(shares == filled && at == price);
            // Rounded towards the maker: at least its price when it sells, at most its price when it buys.
            assert(isBuy ? uint256(money) * 1000 >= raw : uint256(money) * 1000 <= raw);
        }
    }

    function testMakerMayTakeItsOwnOrder() public {
        deposit(wallet(ONE), 100e6);
        int256[8] memory before_;
        for (uint256 x; x < 8; ++x) before_[x] = accountIn(pool, wallet(ONE), x);
        JointBookPool.Fill memory f = signed(order(ONE, 3, 8, false, 450, 20e6), ONE, 20e6);
        tradeAs(wallet(ONE), inside(3, 8, true, 20e6), one(f));
        for (uint256 x; x < 8; ++x) assert(accountIn(pool, wallet(ONE), x) == before_[x]);
    }

    function testOrderHashFollowsTheTypedDataRules() public view {
        JointBookPool.Order memory o = order(ONE, 3, 8, false, 450, 20e6);
        bytes32 kind = keccak256(
            "Order(address maker,uint32 scope,uint8 mask,bool isBuy,uint16 price,uint128 quantity,uint64 expiry,uint64 round,uint64 nonce)"
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Flurbo Joint Book"),
                keccak256("1"),
                uint256(10143),
                address(pool)
            )
        );
        bytes32 body = keccak256(
            abi.encode(kind, o.maker, o.scope, o.mask, o.isBuy, o.price, o.quantity, o.expiry, o.round, o.nonce)
        );
        assert(pool.hashOrder(o) == keccak256(abi.encodePacked("\x19\x01", domain, body)));
    }

    /// @dev A broken signature recovers to nobody, and nobody must not count as the maker.
    function testNobodyIsNotAMaker() public {
        JointBookPool.Order memory o = order(ONE, 3, 8, false, 450, 20e6);
        o.maker = address(0);
        expectSkip(signed(o, ONE, 10e6), JointBookPool.Skip.Signature);
        JointBookPool.Fill memory f = signed(o, ONE, 10e6);
        f.signature = new bytes(65);
        expectSkip(f, JointBookPool.Skip.Signature);
        f.signature = "";
        expectSkip(f, JointBookPool.Skip.Signature);
    }

    function testAnOrderCountsInOnePoolOnly() public {
        deposit(wallet(ONE), 100e6);
        JointBookPool.Fill memory f = signed(order(ONE, 3, 8, false, 450, 20e6), ONE, 1e6);
        expectFill(f);
        pool = workedPool();
        enroll(ONE, 0);
        enroll(RETAIL, 0);
        deposit(wallet(ONE), 100e6);
        expectSkip(f, JointBookPool.Skip.Signature);
    }

    // ---- claims ----

    function testOnlyListedClaims() public {
        uint32[] memory shape = new uint32[](3);
        shape[0] = 7;
        shape[1] = 8;
        shape[2] = 24;
        pool = build(5, sequence(5), shape, noOpening(), 100e6, 400);
        enroll(RETAIL, 1000e6);
        address who = wallet(RETAIL);
        tradeAs(who, take(5, 8, true, 1e6), none());
        tradeAs(who, take(24, 8, true, 1e6), none());
        // Questions 0 and 3 never share a group, and question 5 does not exist.
        bytes4 invalid = M.InvalidClaim.selector;
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(9, 8, true, 1e6), none()))) == invalid);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(32, 2, true, 1e6), none()))) == invalid);
        // "Question 0, whatever question 1 does" is a claim on question 0 alone.
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 10, true, 1e6), none()))) == invalid);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 15, true, 1e6), none()))) == invalid);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 0, true, 1e6), none()))) == invalid);
        assert(refused(who, abi.encodeCall(JointBookPool.price, (9, 8))) == invalid);
        assert(refused(who, abi.encodeCall(JointBookPool.quoteHouse, (3, 10, true, 1e6, who))) == invalid);
    }

    function testBothWordingsAreOneTrade() public {
        for (uint8 i; i < 4; ++i) {
            bool yes = i & 1 == 0;
            bool buys = i & 2 == 0;
            uint8 mask = yes ? 8 : 7;
            (int256[8] memory a, bytes32 tablesA, uint128 paidA) = runWording(3, mask, buys);
            (int256[8] memory b, bytes32 tablesB, uint128 paidB) = runWording(3, 15 ^ mask, !buys);
            for (uint256 x; x < 8; ++x) assert(a[x] == b[x]);
            assert(tablesA == tablesB);
            assert(uint256(paidA) + paidB == 25e6);
        }
    }

    function runWording(uint32 scope, uint8 mask, bool isBuy)
        private
        returns (int256[8] memory values, bytes32 tables, uint128 amount)
    {
        pool = workedPool();
        enroll(RETAIL, 0);
        enroll(ONE, 0);
        deposit(wallet(RETAIL), 60e6);
        deposit(wallet(ONE), 60e6);
        bool takerBuysStored = isBuy == (mask & 1 == 0);
        JointBookPool.Order memory o = order(ONE, scope, 8, !takerBuysStored, takerBuysStored ? 421 : 379, 11_111_111);
        vm.recordLogs();
        amount = tradeAs(wallet(RETAIL), inside(scope, mask, isBuy, 25e6), one(signed(o, ONE, ALL)));
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        JointVm.Log memory last = logs[logs.length - 1];
        // The trader's own words come back.
        assert(last.topics[0] == keccak256("Traded(address,uint32,uint256,bool,uint128,uint128)"));
        assert(uint256(last.topics[2]) == scope && uint256(last.topics[3]) == mask);
        (bool side, uint128 q, uint128 c) = abi.decode(last.data, (bool, uint128, uint128));
        assert(side == isBuy && q == 25e6 && c == amount);
        for (uint256 x; x < 8; ++x) values[x] = accountIn(pool, wallet(RETAIL), x);
        tables = keccak256(abi.encode(pool.houseTables()));
    }

    // ---- money ----

    function testMixedQuoteIsExact() public {
        deposit(wallet(ONE), 100e6);
        for (uint8 i; i < 8; ++i) {
            bool isBuy = i & 1 == 0;
            uint8 mask = i & 2 == 0 ? 8 : 7;
            if (i & 4 == 4) pool.setMaker(wallet(RETAIL), true);
            bool buysStored = isBuy == (mask == 8);
            (uint256 lower, uint256 upper) = pool.price(3, 8);
            uint16 price = buysStored ? uint16(upper / 1e15 + 4) : uint16(lower / 1e15 - 4);
            JointBookPool.Order memory o = order(ONE, 3, 8, !buysStored, price, 7_777_777);
            o.nonce = i;
            uint256 raw = uint256(7_777_777) * price;
            uint256 stored = buysStored ? (raw + 999) / 1000 : raw / 1000;
            uint256 own = mask == 8 ? stored : 7_777_777 - stored;
            (uint128 rest,) = pool.quoteHouse(3, mask, isBuy, 20e6 - 7_777_777, wallet(RETAIL));
            JointBookPool.Take memory t = inside(3, mask, isBuy, 20e6);
            t.pull = 40e6;
            assert(tradeAs(wallet(RETAIL), t, one(signed(o, ONE, ALL))) == own + rest);
        }
    }

    function testApprovedMakerPaysNoFee() public {
        (uint128 withFee, uint128 fee) = pool.quoteHouse(3, 8, true, 20e6, wallet(ONE));
        pool.setMaker(wallet(ONE), true);
        (uint128 without, uint128 zero) = pool.quoteHouse(3, 8, true, 20e6, wallet(ONE));
        assert(zero == 0 && fee > 0 && withFee == without + fee);
        // Selling: what comes in is higher by the fee.
        (uint128 sold,) = pool.quoteHouse(3, 8, false, 20e6, wallet(ONE));
        (uint128 soldWithFee, uint128 sellFee) = pool.quoteHouse(3, 8, false, 20e6, wallet(TWO));
        assert(sold == soldWithFee + sellFee && sellFee > 0);
        pool.setMaker(wallet(ONE), false);
        (uint128 again,) = pool.quoteHouse(3, 8, true, 20e6, wallet(ONE));
        assert(again == withFee);
        assert(refused(wallet(ONE), abi.encodeCall(JointBookPool.setMaker, (wallet(ONE), true))) == JointBookPool.Unauthorized.selector);
        assert(pool.approvedMaker(wallet(ONE)) == false);
    }

    function testExactPullAndPush() public {
        for (uint8 i; i < 2; ++i) {
            uint8 mask = i == 0 ? 8 : 7;
            address who = wallet(RETAIL);
            uint256 before_ = token.balanceOf(who);
            uint128 paid = tradeAs(who, take(3, mask, true, 20e6), none());
            assert(before_ - token.balanceOf(who) == paid);
            (int128 cash,,) = pool.accountOf(who);
            assert(cash == 0 && pool.freeCash(who) == 0);
            uint128 got = tradeAs(who, take(3, mask, false, 20e6), none());
            assert(before_ - token.balanceOf(who) == paid - got);
            for (uint256 x; x < 8; ++x) assert(accountIn(pool, who, x) == 0);
        }
    }

    function testExactOnlyFitsItsOwnSide() public {
        JointBookPool.Take memory t = take(3, 8, true, 1e6);
        t.push = ALL;
        assert(refused(wallet(RETAIL), abi.encodeCall(JointBookPool.trade, (t, none()))) == JointBookPool.InvalidTransfer.selector);
        t = take(3, 8, false, 1e6);
        t.pull = ALL;
        assert(refused(wallet(RETAIL), abi.encodeCall(JointBookPool.trade, (t, none()))) == JointBookPool.InvalidTransfer.selector);
    }

    function testPullAnAmountAndPushAnAmount() public {
        address who = wallet(RETAIL);
        JointBookPool.Take memory t = take(3, 8, true, 20e6);
        t.pull = 30e6;
        t.push = 5e6;
        uint128 paid = tradeAs(who, t, none());
        assert(token.balanceOf(who) == 1000e6 - 25e6);
        (int128 cash,,) = pool.accountOf(who);
        assert(cash == int128(25e6 - paid));
        t.push = 60e6;
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (t, none()))) == JointBookPool.Insolvent.selector);
    }

    function testCannotSellWhatIsNotHeld() public {
        bytes4 insolvent = JointBookPool.Insolvent.selector;
        address who = wallet(RETAIL);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, false, 1e6), none()))) == insolvent);
        tradeAs(who, take(3, 8, true, 5e6), none());
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, false, 5e6 + 1), none()))) == insolvent);
        // Shares of "A" cover a sale of "A and B", which pays only when "A" pays.
        tradeAs(who, take(1, 2, true, 5e6), none());
        tradeAs(who, take(3, 8, false, 10e6), none());
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, false, 1), none()))) == insolvent);
    }

    /// @dev Both sides of a question become cash inside the account, at exactly one each.
    function testCompleteSetsBecomeCash() public {
        address who = wallet(RETAIL);
        uint128 a = tradeAs(who, take(1, 2, true, 10e6), none());
        uint128 b = tradeAs(who, take(1, 1, true, 10e6), none());
        (int128 cash,, Q.Factor[] memory tables) = pool.accountOf(who);
        assert(cash == 10e6 && a + b > 10e6);
        for (uint256 x; x < 8; ++x) assert(total(tables, x) == 0);
        vm.prank(who);
        pool.withdraw(10e6);
        assert(token.balanceOf(who) == 1000e6 - a - b + 10e6);
    }

    /// @dev Shares that together pay in every outcome can be taken out as money, although the cash line goes below zero.
    function testFreeCashCountsWhatEveryOutcomePays() public {
        pool = build(3, sequence(3), chain(3, 2), noOpening(), 100e6, 400);
        address who = enroll(RETAIL, 0);
        // "B" sits in the first group and "not (B and C)" in the second. Together they cover every outcome.
        tradeAs(who, take(2, 2, true, 10e6), none());
        tradeAs(who, take(6, 7, true, 10e6), none());
        assert(pool.freeCash(who) == 10e6);
        assert(refused(who, abi.encodeCall(JointBookPool.withdraw, (10e6 + 1))) == JointBookPool.Insolvent.selector);
        vm.prank(who);
        pool.withdraw(10e6);
        (int128 cash,,) = pool.accountOf(who);
        assert(cash == -10e6 && pool.freeCash(who) == 0);
        for (uint256 x; x < 8; ++x) assert(accountIn(pool, who, x) >= 0);
    }

    function testDepositAndWithdrawReportTheMoney() public {
        vm.recordLogs();
        deposit(wallet(ONE), 30e6);
        vm.prank(wallet(ONE));
        pool.withdraw(12e6);
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        int256 seen;
        uint256 moves;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != JointBookPool.CashMoved.selector) continue;
            assert(address(uint160(uint256(logs[i].topics[1]))) == wallet(ONE));
            seen += abi.decode(logs[i].data, (int256));
            moves++;
        }
        assert(seen == 18e6 && moves == 2);
        assert(token.balanceOf(wallet(ONE)) == 1000e6 - 18e6);
    }

    function testBadTokens() public {
        address who = wallet(RETAIL);
        tradeAs(who, take(3, 8, true, 5e6), none());
        deposit(who, 20e6);
        // False, revert, a tax on the receiver, a fee for the sender: money in and money out both refuse.
        for (uint8 mode = 1; mode <= 5; ++mode) {
            if (mode == 4) continue;
            token.setMode(mode);
            refused(who, abi.encodeCall(JointBookPool.deposit, (1e6)));
            refused(who, abi.encodeCall(JointBookPool.withdraw, (1e6)));
            refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 1e6), none())));
            refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, false, 1e6), none())));
        }
        // A token that returns nothing is fine.
        token.setMode(6);
        deposit(who, 1e6);
        vm.prank(who);
        pool.withdraw(1e6);
        tradeAs(who, take(3, 8, true, 1e6), none());
        // Money vanished from the pool: nothing that moves money goes on as if it were there.
        token.setMode(0);
        token.burn(address(pool), 1);
        assert(refused(who, abi.encodeCall(JointBookPool.withdraw, (1e6))) == JointBookPool.UncoveredLiability.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.deposit, (1e6))) == JointBookPool.UncoveredLiability.selector);
        token.mint(address(pool), 1);
        deposit(who, 1e6);
    }

    function testReentryIsRefused() public {
        address who = wallet(RETAIL);
        deposit(who, 20e6);
        bytes[6] memory calls = [
            abi.encodeCall(JointBookPool.deposit, (1)),
            abi.encodeCall(JointBookPool.withdraw, (1)),
            abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 1e6), none())),
            abi.encodeCall(JointBookPool.claim, (who)),
            abi.encodeCall(JointBookPool.withdrawSurplus, ()),
            abi.encodeCall(JointBookPool.fund, ())
        ];
        for (uint256 i; i < calls.length; ++i) {
            token.setCallback(address(pool), calls[i]);
            deposit(who, 1e6);
            assert(!token.callbackSucceeded());
            assert(token.callbackError() == bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        }
    }

    // ---- opening, closing, settling ----

    function testOnlyTheSponsorFundsOnce() public {
        uint32[] memory shape = new uint32[](1);
        shape[0] = 7;
        JointBookPool fresh = new JointBookPool(
            address(token), 3, 100e6, 400, CLOSE, sequence(3), shape, workedOpening(), address(this), RULES, pricer
        );
        JointBookPool old = pool;
        pool = fresh;
        enroll(RETAIL, 1000e6);
        address who = wallet(RETAIL);
        assert(refused(who, abi.encodeCall(JointBookPool.fund, ())) == JointBookPool.Unauthorized.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.deposit, (1e6))) == JointBookPool.NotFunded.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 1e6), none()))) == JointBookPool.NotFunded.selector);
        token.mint(address(this), fresh.requiredFunding());
        token.approve(address(fresh), fresh.requiredFunding());
        fresh.fund();
        assert(fresh.funded() && token.balanceOf(address(fresh)) == fresh.requiredFunding());
        assert(refused(address(this), abi.encodeCall(JointBookPool.fund, ())) == JointBookPool.AlreadyFunded.selector);
        pool = old;
    }

    function testPublicFacts() public view {
        assert(pool.protocolVersion() == 6);
        assert(pool.EXACT() == ALL);
        assert(address(pool.collateral()) == address(token) && pool.eventCount() == 3 && pool.liquidity() == 100e6);
        assert(pool.feeBps() == 400 && pool.closesAt() == CLOSE && pool.sponsor() == address(this));
        assert(pool.resolver() == address(this) && pool.settlementRulesHash() == RULES);
        assert(address(pool.pricer()) == address(pricer));
        assert(pool.eliminationOrder().length == 3 && pool.eliminationOrder()[2] == 2);
        assert(pool.claimShape().length == 1 && pool.claimShape()[0] == 7);
        assert(keccak256(abi.encode(pool.openingTables())) == keccak256(abi.encode(workedOpening())));
        assert(keccak256(abi.encode(pool.houseTables())) == keccak256(abi.encode(workedOpening())));
        assert(!pool.resolved() && pool.surplus() == 0 && pool.payout(wallet(RETAIL)) == 0);
    }

    struct Setup {
        address token;
        uint8 events;
        uint128 depth;
        uint16 fee;
        uint64 close;
        uint8[] order;
        uint32[] shape;
        Q.Factor[] opening;
        address resolver;
        bytes32 rules;
        address pricer;
    }

    function fresh_(Setup memory s) external returns (JointBookPool) {
        return new JointBookPool(
            s.token, s.events, s.depth, s.fee, s.close, s.order, s.shape, s.opening, s.resolver, s.rules, JointPricer(s.pricer)
        );
    }

    function good() private view returns (Setup memory s) {
        s = Setup(address(token), 4, 100e6, 400, CLOSE, sequence(4), new uint32[](2), new Q.Factor[](1), address(this), RULES, address(pricer));
        s.shape[0] = 7;
        s.shape[1] = 9;
        // Question 0 sits in both groups, so it is summed out last.
        s.order[0] = 1;
        s.order[1] = 2;
        s.order[2] = 3;
        s.order[3] = 0;
        s.opening[0] = workedOpening()[0];
    }

    function rejects(Setup memory s, bytes4 why) private {
        try this.fresh_(s) returns (JointBookPool) {
            assert(false);
        } catch (bytes memory reason) {
            assert(why == bytes4(0) || bytes4(reason) == why);
        }
    }

    function testConfigurationIsChecked() public {
        bytes4 invalid = JointBookPool.InvalidConfiguration.selector;
        this.fresh_(good());
        Setup memory s = good();
        s.token = address(0xdead);
        rejects(s, invalid);
        s = good();
        s.events = 9;
        rejects(s, 0);
        s = good();
        s.events = 1;
        rejects(s, invalid);
        s = good();
        s.depth = 1e6 - 1;
        rejects(s, invalid);
        s = good();
        s.fee = 2001;
        rejects(s, invalid);
        s = good();
        s.close = START;
        rejects(s, invalid);
        s = good();
        s.order[1] = 0;
        rejects(s, F.InvalidOrder.selector);
        s = good();
        s.resolver = address(0xdead);
        rejects(s, invalid);
        s = good();
        s.rules = 0;
        rejects(s, invalid);
        s = good();
        s.pricer = address(new LsPricer());
        rejects(s, JointBookPool.InvalidPricer.selector);
        s.pricer = address(0xdead);
        rejects(s, JointBookPool.InvalidPricer.selector);
        s = good();
        vm.chainId(1);
        rejects(s, invalid);
        vm.chainId(10143);
    }

    function testShapeAndOpeningAreChecked() public {
        bytes4 invalid = JointBookPool.InvalidConfiguration.selector;
        Setup memory s = good();
        s.shape[1] = 7; // the same group twice, and question 3 in none
        rejects(s, invalid);
        s = good();
        s.shape[1] = 1; // question 3 is in no group
        rejects(s, invalid);
        s = good();
        s.shape[1] = 15; // four questions
        rejects(s, 0);
        s = good();
        s.shape[1] = 24; // question 4 does not exist
        rejects(s, 0);
        s = good();
        s.shape[1] = 0;
        rejects(s, invalid);
        s = good();
        s.shape = new uint32[](0);
        rejects(s, invalid);
        s = good();
        s.opening[0].scope = 3; // not a group
        rejects(s, invalid);
        s = good();
        s.opening[0].values[2] = 1; // still zero at two entries, so allowed
        this.fresh_(s);
        for (uint256 j; j < 8; ++j) s.opening[0].values[j] += 1;
        rejects(s, invalid); // the smallest entry must be zero
        s = good();
        s.opening[0].values = new uint128[](4);
        rejects(s, invalid);
        s = good();
        s.opening = new Q.Factor[](2);
        s.opening[0] = workedOpening()[0];
        s.opening[1] = workedOpening()[0];
        rejects(s, invalid); // one table per group
        s = good();
        s.opening[0].values[0] = 20_000e6;
        rejects(s, 0); // beyond the range in which prices can be worked out
    }

    /// @dev With the hub first the pool cannot be priced, with the hub last it can.
    function testOrderOfTheQuestionsDecides() public {
        Setup memory s = good();
        s.events = 5;
        s.opening = noOpening();
        s.shape = new uint32[](4);
        for (uint256 i; i < 4; ++i) s.shape[i] = uint32(1) | (uint32(2) << uint32(i));
        s.order = sequence(5);
        rejects(s, F.WidthExceeded.selector);
        for (uint8 i; i < 4; ++i) s.order[i] = i + 1;
        s.order[4] = 0;
        this.fresh_(s);
    }

    function testSizeAndTimeLimits() public {
        address who = wallet(RETAIL);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 0), none()))) == JointBookPool.InvalidQuantity.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 100e6 + 1), none()))) == JointBookPool.InvalidQuantity.selector);
        JointBookPool.Take memory t = take(3, 8, true, 1e6);
        t.deadline = block.timestamp - 1;
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (t, none()))) == JointBookPool.ExpiredDeadline.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.deposit, (0))) == JointBookPool.InvalidQuantity.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.withdraw, (0))) == JointBookPool.InvalidQuantity.selector);
        deposit(who, 50e6);
        vm.warp(CLOSE);
        assert(refused(who, abi.encodeCall(JointBookPool.trade, (take(3, 8, true, 1e6), none()))) == JointBookPool.Closed.selector);
        assert(refused(who, abi.encodeCall(JointBookPool.deposit, (1e6))) == JointBookPool.Closed.selector);
        // Unused money can leave between the close and the result.
        vm.prank(who);
        pool.withdraw(20e6);
        pool.resolve(0, 0);
        assert(refused(who, abi.encodeCall(JointBookPool.withdraw, (1e6))) == JointBookPool.AlreadyResolved.selector);
        assert(pool.claim(who) == 30e6);
    }

    function testOnlyTheResolverResolves() public {
        assert(refused(wallet(ONE), abi.encodeCall(JointBookPool.resolve, (0, 0))) == JointBookPool.Unauthorized.selector);
        bytes4 invalid = JointBookPool.InvalidSettlement.selector;
        assert(refused(address(this), abi.encodeCall(JointBookPool.resolve, (0, 0))) == invalid);
        vm.warp(CLOSE);
        assert(refused(address(this), abi.encodeCall(JointBookPool.resolve, (1, 1))) == invalid);
        assert(refused(address(this), abi.encodeCall(JointBookPool.resolve, (8, 0))) == invalid);
        assert(refused(address(this), abi.encodeCall(JointBookPool.resolve, (0, 8))) == invalid);
        pool.resolve(5, 2);
        assert(pool.resolved() && pool.resolvedState() == 5 && pool.voidMask() == 2);
        assert(refused(address(this), abi.encodeCall(JointBookPool.resolve, (5, 2))) == invalid);
    }

    function testVoidSettlement() public {
        address who = wallet(RETAIL);
        tradeAs(who, take(3, 8, true, 10e6), none()); // A and B
        tradeAs(who, take(4, 2, true, 7e6), none()); // C
        address seller = wallet(TWO);
        deposit(seller, 20e6);
        uint128 got = tradeAs(seller, inside(2, 2, false, 9e6), none()); // sells B
        vm.warp(CLOSE);
        pool.resolve(1, 6); // A yes, B and C void
        assert(pool.payout(who) == 5e6 + 3_500_000);
        assert(pool.payout(seller) == 20e6 + got - 4_500_000);
        pool.claim(who);
        pool.claim(seller);
    }

    function testClaimPaysOnce() public {
        address who = wallet(RETAIL);
        tradeAs(who, take(3, 8, true, 10e6), none());
        deposit(who, 3e6);
        assert(refused(who, abi.encodeCall(JointBookPool.claim, (who))) == JointBookPool.NotResolved.selector);
        vm.warp(CLOSE);
        pool.resolve(3, 0);
        assert(pool.payout(who) == 13e6);
        uint256 before_ = token.balanceOf(who);
        uint256 callerBefore = token.balanceOf(wallet(TWO));
        vm.recordLogs();
        // Anyone may send it, only the holder is paid.
        vm.prank(wallet(TWO));
        assert(pool.claim(who) == 13e6);
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != JointBookPool.Paid.selector) continue;
            assert(address(uint160(uint256(logs[i].topics[1]))) == who && abi.decode(logs[i].data, (uint128)) == 13e6);
            seen = true;
        }
        assert(seen && token.balanceOf(who) == before_ + 13e6 && token.balanceOf(wallet(TWO)) == callerBefore);
        assert(pool.payout(who) == 0);
        assert(refused(who, abi.encodeCall(JointBookPool.claim, (who))) == JointBookPool.NothingToPay.selector);
        (int128 cash,, Q.Factor[] memory tables) = pool.accountOf(who);
        assert(cash == 0);
        for (uint256 x; x < 8; ++x) assert(total(tables, x) == 0);
    }

    function testSurplusOnlyAfterResolve() public {
        address who = wallet(RETAIL);
        uint128 paid = tradeAs(who, take(3, 8, true, 10e6), none());
        assert(pool.surplus() == 0);
        assert(refused(who, abi.encodeCall(JointBookPool.withdrawSurplus, ())) == JointBookPool.NotResolved.selector);
        vm.warp(CLOSE);
        assert(pool.surplus() == 0);
        pool.resolve(3, 0);
        uint128 rest = pool.surplus();
        assert(rest == pool.requiredFunding() + paid - 10e6);
        uint256 before_ = token.balanceOf(address(this));
        vm.recordLogs();
        vm.prank(who);
        assert(pool.withdrawSurplus() == rest);
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) assert(logs[i].topics[0] != JointBookPool.Paid.selector);
        assert(logs[logs.length - 1].topics[0] == JointBookPool.SurplusWithdrawn.selector);
        assert(token.balanceOf(address(this)) == before_ + rest);
        assert(token.balanceOf(address(pool)) == 10e6 && pool.surplus() == 0);
        assert(refused(who, abi.encodeCall(JointBookPool.withdrawSurplus, ())) == JointBookPool.NoSurplus.selector);
        pool.claim(who);
        assert(token.balanceOf(address(pool)) == 0);
        // Money sent to the pool by mistake goes to the sponsor, not into a hole.
        token.mint(address(pool), 5);
        assert(pool.withdrawSurplus() == 5);
    }

    function testAnUnusedPoolGivesEverythingBack() public {
        uint256 before_ = token.balanceOf(address(this));
        vm.warp(CLOSE);
        pool.resolve(0, 7);
        assert(pool.withdrawSurplus() == pool.requiredFunding());
        assert(token.balanceOf(address(this)) - before_ == pool.requiredFunding());
    }

    function testResolverBindsVersionSix() public {
        R.Config memory c;
        c.collateral = address(token);
        c.draftHash = keccak256("joint lifecycle fixture");
        c.closesAt = CLOSE;
        c.eventHashes = new bytes32[](4);
        c.observationEnds = new uint64[](4);
        c.routes = new R.Route[](4);
        for (uint256 i; i < 4; ++i) {
            c.eventHashes[i] = bytes32(i + 1);
            c.observationEnds[i] = CLOSE + 1 days;
            c.routes[i] = i == 0 ? R.Route.Mechanical : R.Route.Reality;
        }
        (c.proposer, c.relay) = (address(0xA11CE), address(0xBEEF));
        (c.bond, c.assertionPeriod, c.challengePeriod) = (1e6, 3600, 3600);
        (c.reportPeriod, c.arbitrationPeriod) = (90 days, 90 days);

        // Pools of the older kind still bind.
        R older = new R(c);
        older.bindPool(address(new LsPilotPool(address(token), 4, 10e6, 500, CLOSE, sequence(4), address(older), older.rulesHash())));

        R resolver = new R(c);
        Setup memory s = good();
        (s.resolver, s.rules) = (address(resolver), resolver.rulesHash());
        pool = this.fresh_(s);
        resolver.bindPool(address(pool));
        assert(address(resolver.pool()) == address(pool));
        // The sponsor is whoever deployed, here this test.
        assert(pool.sponsor() == address(this));
        token.mint(address(this), pool.requiredFunding());
        token.approve(address(pool), pool.requiredFunding());
        pool.fund();
        settleThroughResolver(resolver);
    }

    function settleThroughResolver(R resolver) private {
        enroll(RETAIL, 0);
        enroll(ONE, 0);
        deposit(wallet(ONE), 50e6);
        uint256 start_ = token.balanceOf(wallet(RETAIL));
        JointBookPool.Fill memory f = signed(order(ONE, 9, 8, false, 600, 10e6), ONE, 10e6);
        uint128 paid = tradeAs(wallet(RETAIL), take(9, 8, true, 15e6), one(f));
        token.mint(address(0xA11CE), 1e6);
        vm.prank(address(0xA11CE));
        token.approve(address(resolver), 1e6);
        bytes32 evidence = keccak256("source capture");
        vm.warp(CLOSE + 1 days);
        vm.prank(address(0xA11CE));
        resolver.propose(0, R.Outcome.Yes, evidence, "https://example.org/0.json");
        vm.prank(address(0xBEEF));
        resolver.reportReality(1, R.Outcome.No, evidence, "https://example.org/1.json");
        vm.prank(address(0xBEEF));
        resolver.reportReality(2, R.Outcome.Void, evidence, "https://example.org/2.json");
        vm.prank(address(0xBEEF));
        resolver.reportReality(3, R.Outcome.Yes, evidence, "https://example.org/3.json");
        vm.warp(CLOSE + 1 days + 3600);
        resolver.finalize(0);
        resolver.deliver();
        assert(pool.resolvedState() == 9 && pool.voidMask() == 4);
        assert(pool.claim(wallet(RETAIL)) == 15e6);
        assert(token.balanceOf(wallet(RETAIL)) == start_ - paid + 15e6);
        assert(pool.claim(wallet(ONE)) == 50e6 + 6e6 - 10e6);
        uint256 before_ = token.balanceOf(address(this));
        vm.prank(address(0xBEEF));
        uint128 rest = pool.withdrawSurplus();
        assert(token.balanceOf(address(this)) == before_ + rest && token.balanceOf(address(pool)) == 0);
    }

    // ---- helpers ----

    function near(int256 a, int256 b) private pure returns (bool) {
        return a > b ? a - b <= int256(CENT) : b - a <= int256(CENT);
    }

    /// @dev `hundredths` of a percent, within half of one.
    function nearPercent(uint32 scope, uint8 mask, uint256 hundredths) private view {
        (uint256 lower, uint256 upper) = pool.price(scope, mask);
        assert(within((lower + upper) / 2, hundredths * 1e14, 0.6e14));
    }

    function fillsIn(JointVm.Log[] memory logs) private pure returns (uint128 shares, uint128 money, uint16 price) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != JointBookPool.OrderFilled.selector) continue;
            (,,, uint16 at, uint128 q, uint128 c) = abi.decode(logs[i].data, (uint32, uint8, bool, uint16, uint128, uint128));
            shares += q;
            money += c;
            price = at;
        }
    }

    /// @dev Buys or sells the order's own claim against it, from an account with plenty of money.
    function against(JointBookPool.Fill memory f) private returns (JointVm.Log[] memory) {
        JointBookPool.Take memory t = inside(3, 8, true, 1e6);
        if (f.order.isBuy && f.order.mask == 8 && f.order.price >= 400) t.isBuy = false;
        if (!t.isBuy) t.limit = 0;
        t.pull = 10e6;
        f.quantity = 1e6;
        vm.recordLogs();
        tradeAs(wallet(RETAIL), t, one(f));
        return vm.getRecordedLogs();
    }

    function expectSkip(JointBookPool.Fill memory f, JointBookPool.Skip reason) private {
        JointVm.Log[] memory logs = against(f);
        bool seen;
        bool housed;
        for (uint256 i; i < logs.length; ++i) {
            assert(logs[i].topics[0] != JointBookPool.OrderFilled.selector);
            if (logs[i].topics[0] == JointBookPool.OrderSkipped.selector) {
                assert(abi.decode(logs[i].data, (JointBookPool.Skip)) == reason);
                assert(address(uint160(uint256(logs[i].topics[1]))) == f.order.maker);
                assert(uint256(logs[i].topics[2]) == f.order.nonce);
                seen = true;
            }
            if (logs[i].topics[0] == JointBookPool.HouseTraded.selector) {
                (, uint128 q,,) = abi.decode(logs[i].data, (bool, uint128, uint128, uint128));
                assert(q == 1e6);
                housed = true;
            }
        }
        assert(seen && housed);
    }

    function expectFill(JointBookPool.Fill memory f) private {
        (uint128 shares,, uint16 price) = fillsIn(against(f));
        assert(shares == 1e6 && price == f.order.price);
    }
}
