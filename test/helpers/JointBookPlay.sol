// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredQuote as Q} from "../../src/FactoredQuote.sol";
import {JointBookPool} from "../../src/JointBookPool.sol";
import {JointBookTestBase, JointVm} from "./JointBookTestBase.sol";

/// @dev Test-only. Plays random trades on five questions and keeps a second set of books from the events alone.
abstract contract JointBookPlay is JointBookTestBase {
    uint256 internal constant QUESTIONS = 5;
    uint256 internal constant OUTCOMES = 32;
    uint256 internal constant PLAYERS = 4;
    // Players 1 to 4 of the public mnemonic. Player 4 is the approved maker.
    uint256 internal constant APPROVED = 4;

    int256[32][5] internal booked;
    int256[32] internal houseBooked;
    Q.Factor[] internal rebuilt;
    uint256 internal makerFills;
    uint256 internal trades;
    uint256 internal houseTrades;
    uint256[8] internal skipped;

    function start(uint256 seed) internal {
        seedWith(seed);
        delete booked;
        delete houseBooked;
        delete rebuilt;
        makerFills = 0;
        trades = 0;
        houseTrades = 0;
        delete skipped;
        prepare();
        (uint32[] memory shape, uint8[] memory elimination) = randomShape();
        pool = build(uint8(QUESTIONS), elimination, shape, randomOpening(shape), 100e6, 400);
        for (uint256 x; x < OUTCOMES; ++x) houseBooked[x] = int256(uint256(pool.requiredFunding()));
        Q.Factor[] memory tables = pool.openingTables();
        for (uint256 i; i < tables.length; ++i) rebuilt.push(tables[i]);
        for (uint256 p = 1; p <= PLAYERS; ++p) enroll(p, 1_000_000e6);
        pool.setMaker(wallet(APPROVED), true);
        vm.recordLogs();
        for (uint256 p = 1; p <= PLAYERS; ++p) if (rand(5) != 0) deposit(wallet(p), uint128(1 + rand(150e6)));
        replay();
    }

    function randomShape() private returns (uint32[] memory shape, uint8[] memory elimination) {
        uint256 kind = rand(4);
        elimination = sequence(uint8(QUESTIONS));
        if (kind == 0) return (chain(uint8(QUESTIONS), 3), elimination);
        if (kind == 1) return (chain(uint8(QUESTIONS), 2), elimination);
        if (kind == 2) {
            shape = new uint32[](3);
            shape[0] = 7;
            shape[1] = 12;
            shape[2] = 24;
            return (shape, elimination);
        }
        // Question 0 sits in every group, so it has to be summed out last.
        shape = new uint32[](4);
        for (uint8 i; i < 4; ++i) {
            shape[i] = uint32(1) | (uint32(2) << i);
            elimination[i] = i + 1;
        }
        elimination[4] = 0;
    }

    function randomOpening(uint32[] memory shape) private returns (Q.Factor[] memory opening) {
        uint256 count = rand(shape.length + 1);
        opening = new Q.Factor[](count);
        for (uint256 i; i < count; ++i) {
            uint128[] memory v = new uint128[](uint256(1) << popcount(shape[i]));
            for (uint256 j; j < v.length; ++j) v[j] = uint128(rand(160e6));
            v[rand(v.length)] = 0;
            opening[i] = Q.Factor(shape[i], v);
        }
    }

    function anyClaim() internal returns (uint32 scope, uint8 mask) {
        uint32[] memory shape = pool.claimShape();
        uint32 group = shape[rand(shape.length)];
        while (true) {
            scope = group & uint32(rand(32));
            uint256 size = popcount(scope);
            if (size == 0) continue;
            mask = uint8(1 + rand((uint256(1) << (uint256(1) << size)) - 2));
            if (usesAll(scope, mask)) return (scope, mask);
        }
    }

    function usesAll(uint32 scope, uint8 mask) private pure returns (bool) {
        uint256 size = popcount(scope);
        for (uint256 q; q < size; ++q) {
            bool matters;
            for (uint256 s; s < uint256(1) << size; ++s) {
                if (((mask >> s) & 1) != ((mask >> (s ^ (uint256(1) << q))) & 1)) matters = true;
            }
            if (!matters) return false;
        }
        return true;
    }

    /// @dev One random step. Returns whether the pool accepted it.
    function step() internal returns (bool ok) {
        uint256 kind = rand(20);
        address who = wallet(1 + rand(PLAYERS));
        if (kind == 0) return attempt(who, abi.encodeCall(JointBookPool.deposit, (uint128(1 + rand(50e6)))));
        if (kind == 1) return attempt(who, abi.encodeCall(JointBookPool.withdraw, (uint128(1 + rand(80e6)))));
        if (kind == 2) return attempt(who, abi.encodeCall(JointBookPool.cancelAll, ()));
        (JointBookPool.Take memory t, JointBookPool.Fill[] memory f) = randomTrade();
        ok = attempt(who, abi.encodeCall(JointBookPool.trade, (t, f)));
        if (ok) trades++;
    }

    function randomTrade() internal returns (JointBookPool.Take memory t, JointBookPool.Fill[] memory f) {
        (uint32 scope, uint8 mask) = anyClaim();
        bool isBuy = rand(2) == 0;
        t = take(scope, mask, isBuy, uint128(1 + rand(rand(4) == 0 ? 100 : 60e6)));
        uint256 paying = rand(4);
        if (paying == 0) {
            t.pull = 0;
            t.push = 0;
        } else if (paying == 1) {
            t.pull = uint128(rand(70e6));
            t.push = uint128(rand(10e6));
        }
        f = new JointBookPool.Fill[](rand(4));
        for (uint256 i; i < f.length; ++i) f[i] = randomFill(scope, mask, isBuy, i);
    }

    function randomFill(uint32 scope, uint8 mask, bool isBuy, uint256 nonce) private returns (JointBookPool.Fill memory) {
        uint8 full = uint8((uint256(1) << (uint256(1) << popcount(scope))) - 1);
        if (mask & 1 == 1) (mask, isBuy) = (full ^ mask, !isBuy);
        (uint256 lower,) = pool.price(scope, mask);
        uint256 middle = lower / 1e15;
        uint256 away = rand(60);
        // Mostly on the side where an order is awake, sometimes on the other.
        bool above = isBuy == (rand(6) != 0);
        uint256 price = above ? middle + 1 + away : (middle > away ? middle - away : 1);
        if (price > 999) price = 999;
        if (price == 0) price = 1;
        uint256 maker = 1 + rand(PLAYERS);
        JointBookPool.Order memory o = order(maker, scope, mask, !isBuy, uint16(price), uint128(1 + rand(50e6)));
        o.nonce = uint64(rand(6) == 0 ? 0 : rand(1e9) * 4 + nonce);
        uint256 flaw = rand(24);
        if (flaw == 0) o.expiry = uint64(block.timestamp - 1);
        if (flaw == 1) o.round += 1;
        if (flaw == 2) o.isBuy = isBuy;
        if (flaw == 3) o.mask = full ^ o.mask;
        return signed(o, flaw == 4 ? 7 : maker, uint128(1 + rand(50e6)));
    }

    function attempt(address who, bytes memory data) internal returns (bool ok) {
        vm.prank(who);
        (ok,) = address(pool).call(data);
        // Logs of a failed call are recorded too, although the chain never keeps them.
        if (ok) replay();
        else vm.getRecordedLogs();
    }

    function playerOf(bytes32 topic) private view returns (uint256) {
        address who = address(uint160(uint256(topic)));
        for (uint256 p = 1; p <= PLAYERS; ++p) if (wallet(p) == who) return p;
        revert("unknown account");
    }

    function add(int256[32] storage row, uint32 scope, uint256 mask, int256 shares, int256 money) private {
        for (uint256 x; x < OUTCOMES; ++x) row[x] += money + (pays(scope, mask, x) ? shares : int256(0));
    }

    /// @dev Knows only the events of section 5.6.
    function replay() internal {
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) if (logs[i].emitter == address(pool)) one(logs[i]);
    }

    function one(JointVm.Log memory log) private {
        bytes32 kind = log.topics[0];
        if (kind == JointBookPool.Traded.selector) {
            (bool isBuy, uint128 q, uint128 c) = abi.decode(log.data, (bool, uint128, uint128));
            int256 sign = isBuy ? int256(1) : int256(-1);
            add(booked[playerOf(log.topics[1])], uint32(uint256(log.topics[2])), uint256(log.topics[3]),
                sign * int256(uint256(q)), -sign * int256(uint256(c)));
        } else if (kind == JointBookPool.OrderFilled.selector) {
            (uint32 scope, uint8 mask, bool makerBuys,, uint128 q, uint128 c) =
                abi.decode(log.data, (uint32, uint8, bool, uint16, uint128, uint128));
            int256 sign = makerBuys ? int256(1) : int256(-1);
            add(booked[playerOf(log.topics[1])], scope, mask, sign * int256(uint256(q)), -sign * int256(uint256(c)));
            makerFills++;
        } else if (kind == JointBookPool.HouseTraded.selector) {
            (bool isBuy, uint128 q, uint128 c,) = abi.decode(log.data, (bool, uint128, uint128, uint128));
            int256 sign = isBuy ? int256(1) : int256(-1);
            uint32 scope = uint32(uint256(log.topics[2]));
            uint8 mask = uint8(uint256(log.topics[3]));
            add(houseBooked, scope, mask, -sign * int256(uint256(q)), sign * int256(uint256(c)));
            moveRebuilt(scope, mask, isBuy, q);
            houseTrades++;
        } else if (kind == JointBookPool.CashMoved.selector) {
            add(booked[playerOf(log.topics[1])], 1, 0, 0, abi.decode(log.data, (int256)));
        } else if (kind == JointBookPool.OrderSkipped.selector) {
            skipped[uint8(abi.decode(log.data, (JointBookPool.Skip)))]++;
        }
    }

    function moveRebuilt(uint32 scope, uint8 mask, bool isBuy, uint128 q) private {
        uint256 index;
        while (rebuilt[index].scope & scope != scope) index++;
        Q.Factor memory t = rebuilt[index];
        uint128 least = type(uint128).max;
        for (uint256 s; s < t.values.length; ++s) {
            if (pays(scope, mask, spread(t.scope, s)) == isBuy) t.values[s] += q;
            if (t.values[s] < least) least = t.values[s];
        }
        for (uint256 s; s < t.values.length; ++s) t.values[s] -= least;
        rebuilt[index] = t;
    }

    function spread(uint32 scope, uint256 local) internal pure returns (uint256 state) {
        uint256 index;
        for (uint256 bit; bit < 32; ++bit) {
            if ((scope >> bit) & 1 == 1) {
                if ((local >> index) & 1 == 1) state |= uint256(1) << bit;
                index++;
            }
        }
    }

    // ---- what must hold after every step ----

    /// @dev No account and not the house can end below zero, and together they hold exactly the pool's money.
    function checkBalances() internal view {
        (, , Q.Factor[] memory t1) = pool.accountOf(wallet(1));
        assert(t1.length == pool.claimShape().length);
        int256 held = int256(token.balanceOf(address(pool)));
        for (uint256 x; x < OUTCOMES; ++x) {
            int256 sum = houseBooked[x];
            assert(sum >= 0);
            for (uint256 p = 1; p <= PLAYERS; ++p) {
                int256 value = accountIn(pool, wallet(p), x);
                assert(value >= 0);
                sum += value;
            }
            assert(sum == held);
        }
    }

    /// @dev The second set of books agrees with the contract in every outcome, to the last millionth.
    function checkRebuilt() internal view {
        for (uint256 p = 1; p <= PLAYERS; ++p) {
            for (uint256 x; x < OUTCOMES; ++x) assert(accountIn(pool, wallet(p), x) == booked[p][x]);
        }
        Q.Factor[] memory tables = pool.houseTables();
        for (uint256 i; i < tables.length; ++i) {
            assert(tables[i].scope == rebuilt[i].scope);
            for (uint256 s; s < tables[i].values.length; ++s) assert(tables[i].values[s] == rebuilt[i].values[s]);
        }
    }

    /// @dev Average over every answer of the void questions, rounded down.
    function average(int256[32] storage row, uint32 yes, uint32 voided) internal view returns (int256) {
        int256 sum;
        int256 count;
        for (uint256 x; x < OUTCOMES; ++x) {
            if ((x & ~uint256(voided)) != yes) continue;
            sum += row[x];
            count++;
        }
        assert(sum >= 0);
        return sum / count;
    }

    function settle() internal {
        vm.warp(CLOSE);
        uint32 voided = rand(2) == 0 ? 0 : uint32(rand(OUTCOMES));
        uint32 yes = uint32(rand(OUTCOMES)) & ~voided;
        assert(pool.surplus() == 0);
        pool.resolve(yes, voided);
        assert(int256(uint256(pool.surplus())) == average(houseBooked, yes, voided));
        uint256 paid;
        for (uint256 p = 1; p <= PLAYERS; ++p) {
            address who = wallet(p);
            uint128 expected = uint128(uint256(average(booked[p], yes, voided)));
            assert(pool.payout(who) == expected);
            if (expected == 0) continue;
            uint256 before_ = token.balanceOf(who);
            // Half of the time the sponsor is paid first: it must not touch what holders are owed.
            if (rand(2) == 0 && pool.surplus() != 0) pool.withdrawSurplus();
            assert(pool.claim(who) == expected);
            assert(token.balanceOf(who) == before_ + expected);
            paid += expected;
        }
        uint256 rest = token.balanceOf(address(pool));
        if (pool.surplus() != 0) rest -= pool.withdrawSurplus();
        assert(rest <= PLAYERS);
        assert(token.balanceOf(address(pool)) == rest);
        vm.getRecordedLogs();
    }
}
