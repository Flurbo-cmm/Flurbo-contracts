// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredCost as F} from "../src/FactoredCost.sol";
import {FactoredQuote as Q} from "../src/FactoredQuote.sol";
import {QuoteMath} from "../src/QuoteMath.sol";
import {JointBookMath as M} from "../src/JointBookMath.sol";
import {JointBookTestBase} from "./helpers/JointBookTestBase.sol";

contract JointMathHarness {
    function checkClaim(uint32 scope, uint8 mask) external pure returns (uint8) {
        return M.checkClaim(scope, mask);
    }

    function lift(uint32 scope, uint8 mask, uint32 group) external pure returns (uint8) {
        return M.lift(scope, mask, group);
    }

    function shift(uint128[] memory values, uint8 mask, uint128 quantity) external pure returns (uint128[] memory, uint128) {
        uint128 moved = M.shift(values, mask, quantity);
        return (values, moved);
    }
}

contract JointBookMathTest is JointBookTestBase {
    JointMathHarness private harness;

    function setUp() public {
        prepare();
        harness = new JointMathHarness();
    }

    function book(uint8 events, uint32[] memory shape, uint128 largest) private returns (M.Book memory b) {
        b = M.Book(events, 6, 400, uint128(1e6 + rand(500e6)), sequence(events), new Q.Factor[](shape.length));
        for (uint256 i; i < shape.length; ++i) {
            uint128[] memory v = new uint128[](uint256(1) << popcount(shape[i]));
            if (rand(4) != 0) {
                for (uint256 j; j < v.length; ++j) v[j] = uint128(rand(uint256(largest) + 1) * b.depth / 100e6);
                v[rand(v.length)] = 0;
            }
            b.tables[i] = Q.Factor(shape[i], v);
        }
    }

    function anyBook(uint256 seed, uint128 largest) private returns (M.Book memory) {
        seedWith(seed);
        uint8 events = uint8(2 + rand(5));
        uint8 size = events == 2 || rand(2) == 0 ? 2 : 3;
        return book(events, chain(events, size), largest);
    }

    function anyMask(uint32 scope) private returns (uint8) {
        uint256 full = (uint256(1) << (uint256(1) << popcount(scope))) - 1;
        return uint8(1 + rand(full - 1));
    }

    function refusesClaim(uint32 scope, uint8 mask) private view returns (bool) {
        try harness.checkClaim(scope, mask) returns (uint8) {
            return false;
        } catch (bytes memory reason) {
            return bytes4(reason) == M.InvalidClaim.selector;
        }
    }

    function testVersion() public view {
        assert(pricer.version() == 2);
    }

    function testClaimRules() public view {
        assert(harness.checkClaim(1, 2) == 3);
        assert(harness.checkClaim(3, 8) == 15);
        assert(harness.checkClaim(7, 128) == 255);
        // Nothing, everything, no question, four questions.
        assert(refusesClaim(1, 0) && refusesClaim(1, 3) && refusesClaim(3, 15) && refusesClaim(7, 255));
        assert(refusesClaim(0, 1) && refusesClaim(15, 1));
        // Bits beyond the claim's own outcomes.
        assert(refusesClaim(1, 4) && refusesClaim(3, 16));
        // Written on two or three questions, but the answer to one of them does not matter.
        assert(refusesClaim(3, 10) && refusesClaim(3, 12) && refusesClaim(3, 3) && refusesClaim(3, 5));
        assert(refusesClaim(7, 0xF0) && refusesClaim(7, 0xCC) && refusesClaim(7, 0xAA) && refusesClaim(7, 0x88));
        // Exclusive or, and "at least two of three", depend on all of their questions.
        assert(harness.checkClaim(3, 6) == 15 && harness.checkClaim(7, 0xE8) == 255 && harness.checkClaim(7, 0x96) == 255);
    }

    function testLiftedClaimPaysInTheSameOutcomes() public view {
        uint32[4] memory groups = [uint32(22), 7, 28, 19];
        for (uint256 g; g < 4; ++g) {
            for (uint32 scope = 1; scope < 32; ++scope) {
                if (scope & groups[g] != scope) continue;
                uint256 full = (uint256(1) << (uint256(1) << popcount(scope))) - 1;
                for (uint256 mask; mask <= full; mask += full > 15 ? 7 : 1) {
                    uint8 lifted = harness.lift(scope, uint8(mask), groups[g]);
                    for (uint256 x; x < 32; ++x) assert(pays(scope, mask, x) == pays(groups[g], lifted, x));
                }
            }
        }
    }

    function testFuzzShiftTurnsTheCommonPartIntoMoney(uint256 seed) public {
        seedWith(seed);
        uint128[] memory v = new uint128[](uint256(1) << (1 + rand(3)));
        for (uint256 j; j < v.length; ++j) v[j] = uint128(rand(50e6));
        v[rand(v.length)] = 0;
        uint8 mask = uint8(rand(uint256(1) << v.length));
        uint128 quantity = uint128(rand(60e6));
        (uint128[] memory after_, uint128 moved) = harness.shift(v, mask, quantity);
        uint128 least = type(uint128).max;
        for (uint256 j; j < v.length; ++j) {
            uint128 added = (mask >> j) & 1 == 1 ? quantity : 0;
            assert(uint256(after_[j]) + moved == uint256(v[j]) + added);
            if (after_[j] < least) least = after_[j];
        }
        assert(least == 0);
    }

    function testFuzzPriceBounds(uint256 seed) public {
        M.Book memory b = anyBook(seed, 300e6);
        uint256 index = rand(b.tables.length);
        uint32 group = b.tables[index].scope;
        uint8 mask = anyMask(group);
        (uint256 lower, uint256 upper,) = pricer.price(b, index, mask);
        uint256 exact = chanceOf(b.tables, b.depth, b.events, group, mask);
        assert(lower <= exact && exact <= upper);
        assert(upper - lower < 1e9);
        assert(upper <= WAD);
    }

    /// @dev Tables close to the largest the house accepts, where nearly every claim is almost certain or almost
    /// impossible.
    function testFuzzPriceBoundsAtTheEdge(uint256 seed) public {
        seedWith(seed);
        uint8 events = uint8(2 + rand(5));
        uint32[] memory shape = chain(events, events == 2 || rand(2) == 0 ? 2 : 3);
        M.Book memory b = book(events, shape, uint128(90 * 100e6 / shape.length));
        uint256 index = rand(shape.length);
        uint8 mask = anyMask(shape[index]);
        (uint256 lower, uint256 upper, QuoteMath.CostBounds memory known) = pricer.price(b, index, mask);
        uint256 exact = chanceOf(b.tables, b.depth, b.events, shape[index], mask);
        assert(lower <= exact && exact <= upper && upper <= WAD);
        assert(upper - lower < 1e9);
        uint128 quantity = uint128(1 + rand(b.depth));
        (uint128 cost, uint128 fee) = pricer.charge(b, index, mask, quantity, known);
        assert(uint256(cost) + fee <= quantity);
        assert(uint256(cost) * WAD + 1e18 >= uint256(quantity) * lower);
    }

    function testFuzzChargeMatchesEveryOutcome(uint256 seed) public {
        M.Book memory b = anyBook(seed, 200e6);
        uint256 index = rand(b.tables.length);
        uint8 mask = anyMask(b.tables[index].scope);
        uint128 quantity = uint128(1 + rand(b.depth));
        QuoteMath.CostBounds memory unknown;
        (uint128 cost, uint128 fee) = pricer.charge(b, index, mask, quantity, unknown);
        uint256 before_ = costOf(b.tables, b.depth, b.events);
        uint128[] memory v = b.tables[index].values;
        for (uint256 j; j < v.length; ++j) if ((mask >> j) & 1 == 1) v[j] += quantity;
        uint256 exact = costOf(b.tables, b.depth, b.events) - before_;
        // Never below the true cost, and at most one millionth above it.
        assert(uint256(cost) * 1e12 + 1e8 >= exact);
        assert(cost == quantity || uint256(cost) * 1e12 <= exact + 1e12 + 1e8);
        assert(cost <= quantity);
        uint256 smaller = cost < quantity - cost ? cost : quantity - cost;
        assert(fee == (smaller * 400 + 9999) / 10000);
        assert(uint256(cost) + fee <= quantity);
    }

    function testKnownCostsAreReused() public {
        M.Book memory b = anyBook(77, 200e6);
        QuoteMath.CostBounds memory unknown;
        (,, QuoteMath.CostBounds memory known) = pricer.price(b, 0, 2);
        (uint128 a, uint128 feeA) = pricer.charge(b, 0, 2, 5e6, unknown);
        (uint128 c, uint128 feeC) = pricer.charge(b, 0, 2, 5e6, known);
        assert(a > 0 && a == c && feeA == feeC);
    }

    function testNoFeeWhenTheBookHasNone() public {
        M.Book memory b = anyBook(5, 100e6);
        QuoteMath.CostBounds memory unknown;
        (uint128 cost, uint128 fee) = pricer.charge(b, 0, 2, 5e6, unknown);
        b.feeBps = 0;
        (uint128 free, uint128 zero) = pricer.charge(b, 0, 2, 5e6, unknown);
        assert(fee > 0 && zero == 0 && cost == free);
    }

    function testFuzzSmallestMatchesEveryOutcome(uint256 seed) public {
        M.Book memory b = anyBook(seed, 5000e6);
        uint256 least = type(uint256).max;
        for (uint256 x; x < uint256(1) << b.events; ++x) {
            uint256 value = total(b.tables, x);
            if (value < least) least = value;
        }
        assert(pricer.smallest(b.events, b.order, b.tables) == least);
    }

    /// @dev Someone with a very large account must never make the check itself fail.
    function testSmallestTakesHugeAccounts() public view {
        Q.Factor[] memory tables = new Q.Factor[](1);
        uint128[] memory v = new uint128[](2);
        v[0] = 1e27;
        v[1] = 3e27;
        tables[0] = Q.Factor(1, v);
        assert(pricer.smallest(2, sequence(2), tables) == 1e27);
    }

    function testFunding() public view {
        M.Book memory even = M.Book(8, 6, 400, 100e6, sequence(8), new Q.Factor[](0));
        assert(pricer.funding(even) == 554517745);
        M.Book memory worked = M.Book(3, 6, 400, 100e6, sequence(3), workedOpening());
        assert(within(pricer.funding(worked), 299573228, 2));
    }

    /// @dev A bigger smallest total lowers the deposit by the same amount: the house can never owe it.
    function testFundingSubtractsWhatEveryOutcomeShares() public view {
        Q.Factor[] memory tables = new Q.Factor[](2);
        uint128[] memory a = new uint128[](4);
        a[1] = 40e6;
        a[3] = 40e6;
        uint128[] memory c = new uint128[](4);
        c[0] = 40e6;
        c[2] = 40e6;
        tables[0] = Q.Factor(3, a);
        tables[1] = Q.Factor(5, c);
        M.Book memory b = M.Book(3, 6, 400, 100e6, sequence(3), tables);
        // Together the two tables add 40 in every outcome, so nothing but the even start is left.
        assert(within(pricer.funding(b), 207944155, 2));
    }

    function testTablesStayWhereEveryPriceCanBeWorkedOut() public view {
        uint32[] memory shape = chain(2, 2);
        M.Book memory b = M.Book(2, 6, 400, 100e6, sequence(2), new Q.Factor[](1));
        uint128[] memory v = new uint128[](4);
        QuoteMath.CostBounds memory unknown;
        // One hundred times the depth, less ln 2 of it, is the most that still leaves room for the price pass.
        v[3] = 9930e6;
        b.tables[0] = Q.Factor(shape[0], v);
        pricer.price(b, 0, 8);
        (uint128 cost,) = pricer.charge(b, 0, 8, 685281, unknown);
        assert(cost == 685281);
        try pricer.charge(b, 0, 8, 685282, unknown) returns (uint128, uint128) {
            assert(false);
        } catch (bytes memory reason) {
            assert(bytes4(reason) == M.TableLimit.selector);
        }
        // The way back is always open.
        pricer.charge(b, 0, 7, 100e6, unknown);
    }

    function testRefusesUnpriceableGroups() public view {
        uint32[] memory ring = new uint32[](4);
        ring[0] = 3;
        ring[1] = 6;
        ring[2] = 12;
        ring[3] = 24;
        Q.Factor[] memory tables = new Q.Factor[](5);
        for (uint256 i; i < 4; ++i) tables[i] = Q.Factor(ring[i], new uint128[](4));
        tables[4] = Q.Factor(7, new uint128[](8));
        pricer.funding(M.Book(5, 6, 400, 100e6, sequence(5), tables));
        tables[4] = Q.Factor(21, new uint128[](8));
        try pricer.funding(M.Book(5, 6, 400, 100e6, sequence(5), tables)) returns (uint128) {
            assert(false);
        } catch (bytes memory reason) {
            assert(bytes4(reason) == F.WidthExceeded.selector);
        }
    }
}
