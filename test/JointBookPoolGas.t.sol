// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {JointBookPool} from "../src/JointBookPool.sol";
import {JointBookTestBase} from "./helpers/JointBookTestBase.sol";

/// @dev Eight questions, every group already traded, every maker short of cash so that its worst case has to be
/// worked out, first reads cold. The limits are the plan's table plus ten percent.
contract JointBookPoolGasTest is JointBookTestBase {
    event log_named_uint(string name, uint256 value);

    uint256 private constant TAKER = 9;

    function open(uint8 size) private {
        prepare();
        uint32[] memory shape = chain(8, size);
        pool = build(8, sequence(8), shape, noOpening(), 100e6, 400);
        uint8 every = uint8(uint256(1) << ((uint256(1) << size) - 1));
        for (uint256 maker = 1; maker <= 3; ++maker) {
            address who = enroll(maker, 1_000_000e6);
            deposit(who, 100e6);
            for (uint256 i; i < shape.length; ++i) tradeAs(who, inside(shape[i], every, true, 5e6), none());
            // Two claims from different groups that together pay in every outcome let the cash line go below zero.
            uint32 hub = uint32(1) << (size - 1);
            tradeAs(who, inside(hub, 2, true, 30e6), none());
            tradeAs(who, inside(hub * 3, 7, true, 30e6), none());
            (int128 cash,,) = pool.accountOf(who);
            vm.prank(who);
            pool.withdraw(uint128(cash + 10e6));
            (cash,,) = pool.accountOf(who);
            assert(cash == -10e6 && pool.freeCash(who) >= 10e6);
        }
        enroll(TAKER, 1_000_000e6);
    }

    function measure(uint8 size, uint256 makers, uint256 limit, string memory name) private {
        open(size);
        uint32 scope = pool.claimShape()[4];
        uint8 mask = uint8(uint256(1) << ((uint256(1) << size) - 1));
        (, uint256 upper) = pool.price(scope, mask);
        JointBookPool.Fill[] memory f = new JointBookPool.Fill[](makers);
        for (uint256 i; i < makers; ++i) {
            f[i] = signed(order(i + 1, scope, mask, false, uint16(upper / 1e15 + 1 + i), 1e6), i + 1, 1e6);
        }
        JointBookPool.Take memory t = take(scope, mask, true, 4e6);
        address who = wallet(TAKER);
        vm.cool(address(pool));
        vm.cool(address(token));
        vm.cool(address(pricer));
        vm.prank(who);
        uint256 start = gasleft();
        pool.trade(t, f);
        uint256 used = start - gasleft();
        emit log_named_uint(name, used);
        for (uint256 i; i < makers; ++i) assert(pool.used(f[i].order.maker, f[i].order.nonce) == 1e6);
        assert(used <= limit * 11 / 10);
    }

    function testHouseOnlyPairs() public { measure(2, 0, 1_440_000, "pairs, house only"); }
    function testOneOrderPairs() public { measure(2, 1, 2_440_000, "pairs, one order and house"); }
    function testThreeOrdersPairs() public { measure(2, 3, 3_080_000, "pairs, three orders and house"); }
    function testHouseOnlyThrees() public { measure(3, 0, 2_340_000, "threes, house only"); }
    function testOneOrderThrees() public { measure(3, 1, 3_930_000, "threes, one order and house"); }
    function testThreeOrdersThrees() public { measure(3, 3, 4_860_000, "threes, three orders and house"); }
}
