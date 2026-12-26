// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredQuote as Q} from "./FactoredQuote.sol";
import {JointBookMath as M} from "./JointBookMath.sol";
import {QuoteMath} from "./QuoteMath.sol";

/// @notice The Joint Book's arithmetic as a contract of its own, because pool and pricing together exceed the size limit.
/// @dev Stateless. It holds no money and knows no pool, so one deployment serves every pool.
contract JointPricer {
    function version() external pure returns (uint8) { return 2; }

    function price(M.Book memory b, uint256 index, uint8 mask)
        external
        pure
        returns (uint256 lower, uint256 upper, QuoteMath.CostBounds memory known)
    {
        return M.price(b, index, mask);
    }

    function charge(M.Book memory b, uint256 index, uint8 mask, uint128 quantity, QuoteMath.CostBounds memory known)
        external
        pure
        returns (uint128 cost, uint128 fee)
    {
        return M.charge(b, index, mask, quantity, known);
    }

    function smallest(uint8 events, uint8[] memory order, Q.Factor[] memory tables) external pure returns (uint256) {
        return M.smallest(events, order, tables);
    }

    function funding(M.Book memory b) external pure returns (uint128) {
        return M.funding(b);
    }
}
