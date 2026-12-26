// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {ud} from "@prb/math/src/UD60x18.sol";
import {FactoredCost as F} from "./FactoredCost.sol";
import {FactoredQuote as Q} from "./FactoredQuote.sol";
import {QuoteMath} from "./QuoteMath.sol";

/// @notice Rules and prices of the Joint Book: one table per listed group of questions, one LMSR house of fixed depth.
/// @dev Tables are in collateral atoms with a smallest entry of zero. Local bit i of a scope is its ith set bit.
library JointBookMath {
    error InvalidClaim();
    error TableLimit();

    uint256 internal constant WAD = 1e18;
    uint256 internal constant LN2_WAD = 693147180559945309;
    /// @dev A millionth of a millionth. Covers the rounding of the exponential on top of the bounds of the pass.
    uint256 internal constant PRICE_MARGIN = 1e6;

    struct Book {
        uint8 events;
        uint8 decimals;
        uint16 feeBps;
        uint128 depth;
        uint8[] order;
        Q.Factor[] tables;
    }

    /// @notice Refuses claims that say nothing, or that name a question whose answer does not matter.
    /// @return full The mask of a claim on the same questions that always pays.
    function checkClaim(uint32 scope, uint8 mask) internal pure returns (uint8 full) {
        uint256 size = popcount(scope);
        if (size == 0 || size > 3) revert InvalidClaim();
        full = uint8((uint256(1) << (uint256(1) << size)) - 1);
        if (mask > full) revert InvalidClaim();
        for (uint256 i; i < size; ++i) {
            // The outcomes in which question i is answered no, then the same ones with yes.
            uint256 no = (i == 0 ? 0x55 : i == 1 ? 0x33 : 0x0F) & full;
            if (mask & no == (uint256(mask) >> (uint256(1) << i)) & no) revert InvalidClaim();
        }
    }

    /// @notice The same claim written over all outcomes of a group that contains its questions.
    function lift(uint32 scope, uint8 mask, uint32 group) internal pure returns (uint8 lifted) {
        uint256 states = uint256(1) << popcount(group);
        for (uint256 state; state < states; ++state) {
            uint256 local;
            uint256 index;
            uint256 found;
            for (uint32 rest = group; rest != 0; rest &= rest - 1) {
                if (scope & rest & (~rest + 1) != 0) {
                    local |= ((state >> index) & 1) << found;
                    found++;
                }
                index++;
            }
            if ((mask >> local) & 1 == 1) lifted |= uint8(1 << state);
        }
    }

    /// @notice Adds shares where the claim pays, then takes out what every outcome now has in common.
    /// @return moved The common part. It is money: whoever owns the table owns it in every outcome.
    function shift(uint128[] memory values, uint8 mask, uint128 quantity) internal pure returns (uint128 moved) {
        moved = type(uint128).max;
        for (uint256 i; i < values.length; ++i) {
            if ((mask >> i) & 1 == 1) values[i] += quantity;
            if (values[i] < moved) moved = values[i];
        }
        if (moved != 0) for (uint256 i; i < values.length; ++i) values[i] -= moved;
    }

    /// @notice Published chance of a claim, between two values in WAD.
    /// @dev Adding depth * ln 2 where the claim pays doubles its weight, so the cost rises by depth * ln(1 + chance).
    /// @return lower The chance is at least this.
    /// @return upper The chance is at most this.
    /// @return known The cost of the table as it stands, for `charge`.
    function price(Book memory b, uint256 index, uint8 mask)
        internal
        pure
        returns (uint256 lower, uint256 upper, QuoteMath.CostBounds memory known)
    {
        uint256 scale = QuoteMath.scale(b.decimals);
        uint256 depth = uint256(b.depth) * scale;
        F.Factor[] memory tables = inWad(b.tables, index, scale);
        known = costOf(b, depth, tables);
        uint256 raise = depth * LN2_WAD / WAD;
        uint256[] memory values = tables[tables.length - 1].values;
        for (uint256 i; i < values.length; ++i) if ((mask >> i) & 1 == 1) values[i] += raise;
        QuoteMath.CostBounds memory after_ = costOf(b, depth, tables);
        uint256 least = after_.lowerWad > known.upperWad ? after_.lowerWad - known.upperWad : 0;
        uint256 most = after_.upperWad - known.lowerWad;
        lower = ud(least * WAD / depth).exp().unwrap() - WAD;
        lower = lower > PRICE_MARGIN ? lower - PRICE_MARGIN : 0;
        upper = ud((most * WAD + depth - 1) / depth).exp().unwrap() - WAD + PRICE_MARGIN;
        if (upper > WAD) upper = WAD;
    }

    /// @notice What the house asks for shares of a claim: the rise of its cost, rounded up, and the fee on the
    /// smaller side, rounded up. Together they never exceed the shares.
    /// @param known The cost from `price`, or zeros to work it out here.
    function charge(Book memory b, uint256 index, uint8 mask, uint128 quantity, QuoteMath.CostBounds memory known)
        internal
        pure
        returns (uint128 cost, uint128 fee)
    {
        cost = QuoteMath.fromWadUp(rise(b, index, mask, quantity, known), b.decimals);
        // The rise is below the shares by definition; only the rounding can touch them.
        if (cost > quantity) cost = quantity;
        uint256 smaller = cost < quantity - cost ? cost : quantity - cost;
        fee = uint128((smaller * b.feeBps + 9999) / 10000);
    }

    /// @dev Upper bound of the rise in cost. The common part taken out of the table is added back.
    function rise(Book memory b, uint256 index, uint8 mask, uint128 quantity, QuoteMath.CostBounds memory known)
        private
        pure
        returns (uint256)
    {
        uint256 scale = QuoteMath.scale(b.decimals);
        uint256 depth = uint256(b.depth) * scale;
        F.Factor[] memory tables = inWad(b.tables, index, scale);
        uint256 before_ = known.upperWad == 0 ? costOf(b, depth, tables).lowerWad : known.lowerWad;
        uint256 moved = uint256(shift(b.tables[index].values, mask, quantity)) * scale;
        (tables[tables.length - 1].values,) = scaled(b.tables[index].values, scale);
        checkRange(depth, tables);
        return costOf(b, depth, tables).upperWad + moved - before_;
    }

    function costOf(Book memory b, uint256 depth, F.Factor[] memory tables)
        private
        pure
        returns (QuoteMath.CostBounds memory)
    {
        return F.bounds(b.events, depth, tables, b.order);
    }

    /// @notice The smallest total of the tables over all outcomes, in atoms.
    /// @dev Turned upside down so that the frozen search for a maximum finds it. The liquidity argument only sets the
    /// range of accepted values, so the widest one is used: a large account must never make this check fail.
    function smallest(uint8 events, uint8[] memory order, Q.Factor[] memory tables) internal pure returns (uint256) {
        F.Factor[] memory flipped = new F.Factor[](tables.length);
        uint256 count;
        uint256 sum;
        for (uint256 i; i < tables.length; ++i) {
            uint128[] memory from = tables[i].values;
            uint256 largest;
            uint256 least = type(uint256).max;
            for (uint256 j; j < from.length; ++j) {
                if (from[j] > largest) largest = from[j];
                if (from[j] < least) least = from[j];
            }
            sum += largest;
            if (largest == least) continue;
            uint256[] memory values = new uint256[](from.length);
            for (uint256 j; j < from.length; ++j) values[j] = largest - from[j];
            flipped[count++] = F.Factor(tables[i].scope, values);
        }
        if (count == 0) return sum;
        assembly ("memory-safe") { mstore(flipped, count) }
        return sum - F.maxLiability(events, 1e27, flipped, order);
    }

    /// @notice The most the house can lose from its opening, rounded up.
    /// @dev Checks every listed group at once, with empty tables too, so no later trade can be too wide to price.
    function funding(Book memory b) internal pure returns (uint128) {
        uint256 scale = QuoteMath.scale(b.decimals);
        uint256 depth = uint256(b.depth) * scale;
        F.Factor[] memory tables = Q.toWad(b.tables, scale);
        QuoteMath.CostBounds memory cost = costOf(b, depth, tables);
        checkRange(depth, tables);
        return QuoteMath.fromWadUp(cost.upperWad - smallest(b.events, b.order, b.tables) * scale, b.decimals);
    }

    /// @dev Leaves room for the raise in `price`, so that the chance of every claim can always be worked out.
    function checkRange(uint256 depth, F.Factor[] memory tables) private pure {
        uint256 sum = depth * LN2_WAD / WAD;
        for (uint256 i; i < tables.length; ++i) {
            uint256 largest;
            for (uint256 j; j < tables[i].values.length; ++j) {
                if (tables[i].values[j] > largest) largest = tables[i].values[j];
            }
            sum += largest;
        }
        if (sum > 100 * depth) revert TableLimit();
    }

    /// @dev The tables that matter, with the one at `index` last. Empty ones change nothing and cost gas.
    function inWad(Q.Factor[] memory from, uint256 index, uint256 scale) private pure returns (F.Factor[] memory tables) {
        tables = new F.Factor[](from.length);
        uint256 count;
        for (uint256 i; i < from.length; ++i) {
            if (i == index) continue;
            (uint256[] memory values, bool empty) = scaled(from[i].values, scale);
            if (!empty) tables[count++] = F.Factor(from[i].scope, values);
        }
        (uint256[] memory last,) = scaled(from[index].values, scale);
        tables[count++] = F.Factor(from[index].scope, last);
        assembly ("memory-safe") { mstore(tables, count) }
    }

    function scaled(uint128[] memory from, uint256 scale) private pure returns (uint256[] memory values, bool empty) {
        values = new uint256[](from.length);
        empty = true;
        for (uint256 i; i < from.length; ++i) {
            if (from[i] == 0) continue;
            values[i] = uint256(from[i]) * scale;
            empty = false;
        }
    }

    function popcount(uint32 scope) internal pure returns (uint256 count) {
        for (; scope != 0; scope &= scope - 1) count++;
    }
}
