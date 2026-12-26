// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {ud} from "@prb/math/src/UD60x18.sol";
import {FactoredQuote as Q} from "../../src/FactoredQuote.sol";
import {JointBookPool} from "../../src/JointBookPool.sol";
import {JointPricer} from "../../src/JointPricer.sol";
import {MockCollateral} from "./MockCollateral.sol";

interface JointVm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function chainId(uint256) external;
    function warp(uint256) external;
    function prank(address) external;
    function addr(uint256) external pure returns (address);
    function sign(uint256, bytes32) external pure returns (uint8, bytes32, bytes32);
    function deriveKey(string calldata, uint32) external pure returns (uint256);
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
    function cool(address) external;
}

/// @dev Test-only. Values are recomputed by adding up every outcome, never with the contract's own method.
abstract contract JointBookTestBase {
    JointVm internal constant vm = JointVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 internal constant WAD = 1e18;
    uint64 internal constant START = 1_000_000;
    uint64 internal constant CLOSE = START + 7 days;
    bytes32 internal constant RULES = keccak256("joint book fixture");
    // The public development accounts of anvil.
    string internal constant PUBLIC_DEV_MNEMONIC = "test test test test test test test test test test test junk";

    MockCollateral internal token;
    JointPricer internal pricer;
    JointBookPool internal pool;
    uint256 private entropy;
    uint256[10] private keys;
    address[10] private wallets;

    function prepare() internal {
        vm.chainId(10143);
        vm.warp(START);
        token = new MockCollateral(6);
        pricer = new JointPricer();
        if (keys[0] != 0) return;
        for (uint32 i; i < 10; ++i) {
            keys[i] = vm.deriveKey(PUBLIC_DEV_MNEMONIC, i);
            wallets[i] = vm.addr(keys[i]);
        }
    }

    function seedWith(uint256 seed) internal {
        entropy = seed;
    }

    function rand(uint256 below) internal returns (uint256) {
        entropy = uint256(keccak256(abi.encode(entropy)));
        return entropy % below;
    }

    function key(uint256 index) internal view returns (uint256) {
        return keys[index];
    }

    function wallet(uint256 index) internal view returns (address) {
        return wallets[index];
    }

    function build(uint8 events, uint8[] memory order, uint32[] memory shape, Q.Factor[] memory opening, uint128 depth, uint16 feeBps)
        internal
        returns (JointBookPool made)
    {
        made = new JointBookPool(
            address(token), events, depth, feeBps, CLOSE, order, shape, opening, address(this), RULES, pricer
        );
        token.mint(address(this), made.requiredFunding());
        token.approve(address(made), made.requiredFunding());
        made.fund();
    }

    function enroll(uint256 index, uint256 inWallet) internal returns (address who) {
        who = wallet(index);
        token.mint(who, inWallet);
        vm.prank(who);
        token.approve(address(pool), type(uint256).max);
    }

    function deposit(address who, uint128 amount) internal {
        vm.prank(who);
        pool.deposit(amount);
    }

    function order(uint256 maker, uint32 scope, uint8 mask, bool isBuy, uint16 price, uint128 quantity)
        internal
        view
        returns (JointBookPool.Order memory o)
    {
        address who = wallet(maker);
        (, uint64 round,) = pool.accountOf(who);
        o = JointBookPool.Order(who, scope, mask, isBuy, price, quantity, uint64(block.timestamp + 60), round, uint64(maker * 1000 + price));
    }

    function signed(JointBookPool.Order memory o, uint256 signer, uint128 quantity)
        internal
        view
        returns (JointBookPool.Fill memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key(signer), pool.hashOrder(o));
        return JointBookPool.Fill(o, quantity, abi.encodePacked(r, s, v));
    }

    function none() internal pure returns (JointBookPool.Fill[] memory) {
        return new JointBookPool.Fill[](0);
    }

    function one(JointBookPool.Fill memory a) internal pure returns (JointBookPool.Fill[] memory f) {
        f = new JointBookPool.Fill[](1);
        f[0] = a;
    }

    function two(JointBookPool.Fill memory a, JointBookPool.Fill memory b)
        internal
        pure
        returns (JointBookPool.Fill[] memory f)
    {
        f = new JointBookPool.Fill[](2);
        f[0] = a;
        f[1] = b;
    }

    /// @dev Pays from the wallet when buying, pays out to the wallet when selling.
    function take(uint32 scope, uint8 mask, bool isBuy, uint128 quantity)
        internal
        view
        returns (JointBookPool.Take memory)
    {
        uint128 all = type(uint128).max;
        return JointBookPool.Take(
            scope, mask, isBuy, quantity, isBuy ? all : 0, block.timestamp, isBuy ? all : 0, isBuy ? 0 : all
        );
    }

    /// @dev Stays inside the account: no money moves to or from the wallet.
    function inside(uint32 scope, uint8 mask, bool isBuy, uint128 quantity)
        internal
        view
        returns (JointBookPool.Take memory t)
    {
        t = take(scope, mask, isBuy, quantity);
        t.pull = 0;
        t.push = 0;
    }

    function tradeAs(address who, JointBookPool.Take memory t, JointBookPool.Fill[] memory f) internal returns (uint128) {
        vm.prank(who);
        return pool.trade(t, f);
    }

    function refused(address who, bytes memory data) internal returns (bytes4 reason) {
        vm.prank(who);
        (bool ok, bytes memory result) = address(pool).call(data);
        assert(!ok);
        return result.length >= 4 ? bytes4(result) : bytes4(0);
    }

    // ---- outcomes, added up one by one ----

    function popcount(uint256 value) internal pure returns (uint256 count) {
        for (; value != 0; value &= value - 1) count++;
    }

    function project(uint32 scope, uint256 state) internal pure returns (uint256 local) {
        unchecked {
            uint256 place = 1;
            for (uint256 rest = scope; rest != 0; rest &= rest - 1) {
                if (state & rest & (~rest + 1) != 0) local |= place;
                place <<= 1;
            }
        }
    }

    function pays(uint32 scope, uint256 mask, uint256 state) internal pure returns (bool) {
        return (mask >> project(scope, state)) & 1 == 1;
    }

    function total(Q.Factor[] memory tables, uint256 state) internal pure returns (uint256 sum) {
        for (uint256 i; i < tables.length; ++i) {
            sum += tables[i].values[project(tables[i].scope, state)];
        }
    }

    function accountIn(JointBookPool target, address who, uint256 state) internal view returns (int256) {
        (int128 cash,, Q.Factor[] memory tables) = target.accountOf(who);
        return int256(cash) + int256(total(tables, state));
    }

    /// @dev Weight of every outcome relative to the likeliest one, in WAD.
    function weights(Q.Factor[] memory tables, uint256 depth, uint256 events)
        internal
        pure
        returns (uint256[] memory w, uint256 sum)
    {
        w = new uint256[](uint256(1) << events);
        uint256 largest;
        for (uint256 x; x < w.length; ++x) {
            w[x] = total(tables, x);
            if (w[x] > largest) largest = w[x];
        }
        for (uint256 x; x < w.length; ++x) {
            w[x] = 1e36 / ud((largest - w[x]) * WAD / depth).exp().unwrap();
            sum += w[x];
        }
    }

    function chanceOf(Q.Factor[] memory tables, uint256 depth, uint256 events, uint32 scope, uint256 mask)
        internal
        pure
        returns (uint256)
    {
        (uint256[] memory w, uint256 sum) = weights(tables, depth, events);
        uint256 yes;
        for (uint256 x; x < w.length; ++x) if (pays(scope, mask, x)) yes += w[x];
        return yes * WAD / sum;
    }

    /// @dev b ln sum e^(q/b) in WAD, by enumeration.
    function costOf(Q.Factor[] memory tables, uint256 depth, uint256 events) internal pure returns (uint256) {
        (, uint256 sum) = weights(tables, depth, events);
        uint256 largest;
        for (uint256 x; x < uint256(1) << events; ++x) {
            uint256 value = total(tables, x);
            if (value > largest) largest = value;
        }
        return largest * 1e12 + depth * 1e12 * ud(sum).ln().unwrap() / WAD;
    }

    function within(uint256 a, uint256 b, uint256 room) internal pure returns (bool) {
        return a > b ? a - b <= room : b - a <= room;
    }

    // ---- shapes ----

    function sequence(uint8 events) internal pure returns (uint8[] memory o) {
        o = new uint8[](events);
        for (uint8 i; i < events; ++i) o[i] = i;
    }

    /// @dev Neighbouring questions linked in groups of `size`.
    function chain(uint8 events, uint8 size) internal pure returns (uint32[] memory shape) {
        shape = new uint32[](events - size + 1);
        for (uint256 i; i < shape.length; ++i) shape[i] = uint32((uint256(1) << size) - 1) << uint32(i);
    }

    function noOpening() internal pure returns (Q.Factor[] memory) {
        return new Q.Factor[](0);
    }

    /// @dev The table of the worked example: A, B and C at 60, 50 and 40 percent, "A and B" at 40 percent.
    function workedOpening() internal pure returns (Q.Factor[] memory opening) {
        opening = new Q.Factor[](1);
        uint128[] memory v = new uint128[](8);
        v[0] = 160943791;
        v[1] = 95551145;
        v[3] = 122377543;
        v[5] = 33647224;
        v[7] = 152605630;
        opening[0] = Q.Factor(7, v);
    }

    function workedPool() internal returns (JointBookPool) {
        uint32[] memory shape = new uint32[](1);
        shape[0] = 7;
        return build(3, sequence(3), shape, workedOpening(), 100e6, 400);
    }
}
