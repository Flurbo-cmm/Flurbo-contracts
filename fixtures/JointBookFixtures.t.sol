// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredQuote as Q} from "../src/FactoredQuote.sol";
import {JointBookPool} from "../src/JointBookPool.sol";
import {JointBookPlay} from "../test/helpers/JointBookPlay.sol";
import {JointVm} from "../test/helpers/JointBookTestBase.sol";

interface JointFixtureVm {
    function createDir(string calldata, bool) external;
    function writeFile(string calldata, string calldata) external;
    function writeLine(string calldata, string calldata) external;
    function toString(address) external pure returns (string memory);
    function toString(bytes calldata) external pure returns (string memory);
    function toString(bytes32) external pure returns (string memory);
    function toString(uint256) external pure returns (string memory);
    function toString(int256) external pure returns (string memory);
}

/// @dev Opt-in, local EVM only. Writes the contract's own answers as JSON for the off-chain code to be checked against:
/// FOUNDRY_PROFILE=joint_fixtures forge test --offline
/// Amounts are decimal strings in atoms. The same source gives the same files.
contract JointBookFixtures is JointBookPlay {
    JointFixtureVm private constant files = JointFixtureVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    string private constant FOLDER = "target/joint-fixtures/";

    string private path;
    bool private first;

    // ---- 200 house quotes ----

    function testWriteQuotes() public {
        open("joint-quotes.json", "flurbo.joint-quotes.v1", "books");
        prepare();
        seedWith(20260101);
        for (uint256 b; b < 20; ++b) quoteBook(b);
        close();
    }

    function quoteBook(uint256 b) private {
        uint8 events = [3, 4, 5, 8][b % 4];
        uint16 fee = [400, 100, 1000, 2000, 0][b % 5];
        uint32[] memory shape = chain(events, b % 3 == 0 ? 2 : 3);
        uint128 depth = uint128(10e6 + rand(290e6));
        pool = build(events, sequence(events), shape, tilted(shape, depth), depth, fee);
        enroll(1, 1_000_000e6);
        pool.setMaker(wallet(2), true);
        for (uint256 i; i < b % 6; ++i) {
            (uint32 scope, uint8 mask) = claimIn(shape);
            tradeAs(wallet(1), take(scope, mask, true, uint128(1 + rand(depth))), none());
        }
        string memory rows;
        for (uint256 i; i < 10; ++i) rows = string.concat(rows, i == 0 ? "" : ",\n  ", quoteRow(shape, depth));
        row(string.concat("{", bookFields(), ',"tables":', tablesOf(pool.houseTables()), ',"quotes":[\n  ', rows, "]}"));
    }

    function quoteRow(uint32[] memory shape, uint128 depth) private returns (string memory) {
        (uint32 scope, uint8 mask) = claimIn(shape);
        bool isBuy = rand(2) == 0;
        bool approved = rand(4) == 0;
        uint128 quantity = uint128(1 + rand(rand(5) == 0 ? 50 : depth));
        (uint128 amount, uint128 fee) = pool.quoteHouse(scope, mask, isBuy, quantity, wallet(approved ? 2 : 1));
        (uint256 lower, uint256 upper) = pool.price(scope, mask);
        return string.concat(
            "{", claimFields(scope, mask, isBuy, quantity), ',"approved":', truth(approved), ',"amount":', quoted(amount),
            string.concat(',"fee":', quoted(fee), ',"lowerWad":', quoted(lower), ',"upperWad":', quoted(upper), "}")
        );
    }

    function tilted(uint32[] memory shape, uint128 depth) private returns (Q.Factor[] memory opening) {
        opening = new Q.Factor[](rand(shape.length + 1));
        for (uint256 i; i < opening.length; ++i) {
            uint128[] memory v = new uint128[](uint256(1) << popcount(shape[i]));
            for (uint256 j; j < v.length; ++j) v[j] = uint128(rand(uint256(depth) * 3 / 2));
            v[rand(v.length)] = 0;
            opening[i] = Q.Factor(shape[i], v);
        }
    }

    function claimIn(uint32[] memory shape) private returns (uint32 scope, uint8 mask) {
        while (true) {
            scope = shape[rand(shape.length)] & uint32(rand(256));
            if (scope == 0) continue;
            mask = uint8(1 + rand((uint256(1) << (uint256(1) << popcount(scope))) - 2));
            try pool.price(scope, mask) {
                return (scope, mask);
            } catch {}
        }
    }

    // ---- 50 mixed trades ----

    function testWriteTrades() public {
        open("joint-trades.json", "flurbo.joint-trades.v1", "trades");
        uint256 written;
        for (uint256 seed = 700; written < 50; ++seed) {
            start(seed);
            // One order in six carries the number 0. Cancelled for three makers, so some orders count as used up.
            for (uint256 p = 1; p < PLAYERS; ++p) {
                vm.prank(wallet(p));
                pool.cancel(0);
            }
            uint256 here;
            for (uint256 i; i < 40 && here < 5; ++i) if (mixedTrade()) here++;
            written += here;
        }
        assert(written == 50);
        close();
    }

    /// @dev Only accepted trades in which at least one signed order was filled.
    function mixedTrade() private returns (bool) {
        uint256 taker = 1 + rand(PLAYERS);
        (JointBookPool.Take memory t, JointBookPool.Fill[] memory f) = randomTrade();
        string memory before_ = string.concat(
            "{", bookFields(), ',"timestamp":', files.toString(block.timestamp), ',"tables":', tablesOf(pool.houseTables()),
            ',"accounts":', accounts(), ',"taker":"', files.toString(wallet(taker)), '","take":', takeOf(t)
        );
        string memory orders = fillsOf(f);
        vm.getRecordedLogs();
        vm.prank(wallet(taker));
        (bool ok, bytes memory out) = address(pool).call(abi.encodeCall(JointBookPool.trade, (t, f)));
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) return false;
        bool filled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == JointBookPool.OrderFilled.selector) filled = true;
        }
        if (!filled) return false;
        row(
            string.concat(
                before_, ',"fills":', orders, ',"amount":', quoted(abi.decode(out, (uint128))), ',"logs":',
                logsOf(logs), ',"tablesAfter":', tablesOf(pool.houseTables()), ',"accountsAfter":', accounts(), "}"
            )
        );
        return true;
    }

    // ---- one long run, told only by its events ----

    function testWriteRun() public {
        prepare();
        seedWith(20260102);
        uint32[] memory shape = new uint32[](3);
        (shape[0], shape[1], shape[2]) = (7, 12, 24);
        Q.Factor[] memory opening = new Q.Factor[](1);
        opening[0] = workedOpening()[0];
        vm.recordLogs();
        pool = build(uint8(QUESTIONS), sequence(uint8(QUESTIONS)), shape, opening, 100e6, 400);
        pool.setMaker(wallet(APPROVED), true);
        for (uint256 p = 1; p <= PLAYERS; ++p) enroll(p, 1_000_000e6);

        open("joint-run.json", "flurbo.joint-run.v1", "logs");
        writeLogs();
        for (uint256 p = 1; p <= PLAYERS; ++p) deposit(wallet(p), uint128(40e6 + rand(120e6)));
        writeLogs();
        for (uint256 i; i < 150; ++i) {
            vm.warp(block.timestamp + 1 + rand(3000));
            if (randomCall()) writeLogs();
            else vm.getRecordedLogs();
        }
        files.writeLine(path, string.concat("],", bookFields(), ',"tables":', tablesOf(pool.houseTables()), ","));
        files.writeLine(path, string.concat('"accounts":', accounts(), ',"settlement":'));
        first = true;
        writeSettlement();
        files.writeLine(path, "]}}");
    }

    function randomCall() private returns (bool ok) {
        uint256 kind = rand(24);
        address who = wallet(1 + rand(PLAYERS));
        bytes memory data;
        if (kind == 0) data = abi.encodeCall(JointBookPool.deposit, (uint128(1 + rand(50e6))));
        else if (kind == 1) data = abi.encodeCall(JointBookPool.withdraw, (uint128(1 + rand(60e6))));
        else if (kind == 2) data = abi.encodeCall(JointBookPool.cancelAll, ());
        else if (kind == 3) data = abi.encodeCall(JointBookPool.cancel, (uint64(rand(1000))));
        else {
            (JointBookPool.Take memory t, JointBookPool.Fill[] memory f) = randomTrade();
            data = abi.encodeCall(JointBookPool.trade, (t, f));
        }
        vm.prank(who);
        (ok,) = address(pool).call(data);
    }

    /// @dev Question 1 is void, the others split.
    function writeSettlement() private {
        vm.warp(CLOSE);
        pool.resolve(5, 2);
        string memory owed;
        for (uint256 p = 1; p <= PLAYERS; ++p) {
            address who = wallet(p);
            owed = string.concat(
                owed, p == 1 ? "" : ",", '{"owner":"', files.toString(who), '","payout":', quoted(pool.payout(who)), "}"
            );
        }
        files.writeLine(
            path,
            string.concat(
                '{"yesMask":5,"voidMask":2,"surplus":', quoted(pool.surplus()), ',"payouts":[', owed, '],"logs":['
            )
        );
        for (uint256 p = 1; p <= PLAYERS; ++p) if (pool.payout(wallet(p)) != 0) pool.claim(wallet(p));
        pool.withdrawSurplus();
        writeLogs();
    }

    function writeLogs() private {
        JointVm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) if (logs[i].emitter == address(pool)) row(logOf(logs[i]));
    }

    // ---- JSON ----

    function open(string memory name, string memory schema, string memory list) private {
        files.createDir(FOLDER, true);
        path = string.concat(FOLDER, name);
        files.writeFile(path, "");
        files.writeLine(path, string.concat('{"schema":"', schema, '","chainId":10143,"', list, '":['));
        first = true;
    }

    function close() private {
        files.writeLine(path, "]}");
    }

    function row(string memory value) private {
        files.writeLine(path, first ? value : string.concat(",", value));
        first = false;
    }

    function bookFields() private view returns (string memory) {
        return string.concat(
            '"pool":"', files.toString(address(pool)), '","events":', files.toString(uint256(pool.eventCount())),
            ',"depth":', quoted(pool.liquidity()), ',"feeBps":', files.toString(uint256(pool.feeBps())),
            string.concat(
                ',"order":', small(pool.eliminationOrder()), ',"shape":', scopes(pool.claimShape()), ',"opening":',
                tablesOf(pool.openingTables()), ',"requiredFunding":', quoted(pool.requiredFunding())
            )
        );
    }

    function claimFields(uint32 scope, uint8 mask, bool isBuy, uint128 quantity) private pure returns (string memory) {
        return string.concat(
            '"scope":', files.toString(uint256(scope)), ',"mask":', files.toString(uint256(mask)), ',"isBuy":',
            truth(isBuy), ',"quantity":', quoted(quantity)
        );
    }

    function takeOf(JointBookPool.Take memory t) private pure returns (string memory) {
        return string.concat(
            "{", claimFields(t.scope, t.mask, t.isBuy, t.quantity), ',"limit":', quoted(t.limit), ',"deadline":',
            quoted(t.deadline), ',"pull":', quoted(t.pull), ',"push":', quoted(t.push), "}"
        );
    }

    function fillsOf(JointBookPool.Fill[] memory f) private view returns (string memory all) {
        for (uint256 i; i < f.length; ++i) {
            JointBookPool.Order memory o = f[i].order;
            string memory signedOrder = string.concat(
                '{"maker":"', files.toString(o.maker), '",', claimFields(o.scope, o.mask, o.isBuy, o.quantity),
                ',"price":', files.toString(uint256(o.price)), ',"expiry":', quoted(o.expiry), ',"round":',
                quoted(o.round), ',"nonce":', quoted(o.nonce), "}"
            );
            all = string.concat(
                all, i == 0 ? "" : ",", '{"order":', signedOrder, ',"quantity":', quoted(f[i].quantity),
                string.concat(
                    ',"signature":"', files.toString(f[i].signature), '","digest":"', files.toString(pool.hashOrder(o)),
                    '","usedBefore":', quoted(pool.used(o.maker, o.nonce)), "}"
                )
            );
        }
        return string.concat("[", all, "]");
    }

    function accounts() private view returns (string memory all) {
        for (uint256 p = 1; p <= PLAYERS; ++p) {
            address who = wallet(p);
            (int128 cash, uint64 round, Q.Factor[] memory tables) = pool.accountOf(who);
            all = string.concat(
                all, p == 1 ? "" : ",", '{"owner":"', files.toString(who), '","approved":', truth(pool.approvedMaker(who)),
                string.concat(
                    ',"cash":"', files.toString(int256(cash)), '","round":', quoted(round), ',"freeCash":"',
                    files.toString(pool.freeCash(who)), '","tables":', tablesOf(tables), "}"
                )
            );
        }
        return string.concat("[", all, "]");
    }

    function logsOf(JointVm.Log[] memory logs) private view returns (string memory all) {
        bool any;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool)) continue;
            all = string.concat(all, any ? "," : "", logOf(logs[i]));
            any = true;
        }
        return string.concat("[", all, "]");
    }

    function logOf(JointVm.Log memory log) private view returns (string memory) {
        string memory topics;
        for (uint256 i; i < log.topics.length; ++i) {
            topics = string.concat(topics, i == 0 ? '"' : ',"', files.toString(log.topics[i]), '"');
        }
        return string.concat(
            '{"timestamp":', files.toString(block.timestamp), ',"topics":[', topics, '],"data":"',
            files.toString(log.data), '"}'
        );
    }

    function tablesOf(Q.Factor[] memory tables) private pure returns (string memory all) {
        for (uint256 i; i < tables.length; ++i) {
            string memory values;
            for (uint256 j; j < tables[i].values.length; ++j) {
                values = string.concat(values, j == 0 ? "" : ",", quoted(tables[i].values[j]));
            }
            all = string.concat(
                all, i == 0 ? "" : ",", '{"scope":', files.toString(uint256(tables[i].scope)), ',"values":[', values, "]}"
            );
        }
        return string.concat("[", all, "]");
    }

    function small(uint8[] memory list) private pure returns (string memory all) {
        for (uint256 i; i < list.length; ++i) {
            all = string.concat(all, i == 0 ? "" : ",", files.toString(uint256(list[i])));
        }
        return string.concat("[", all, "]");
    }

    function scopes(uint32[] memory list) private pure returns (string memory all) {
        for (uint256 i; i < list.length; ++i) {
            all = string.concat(all, i == 0 ? "" : ",", files.toString(uint256(list[i])));
        }
        return string.concat("[", all, "]");
    }

    function quoted(uint256 value) private pure returns (string memory) {
        return string.concat('"', files.toString(value), '"');
    }

    function truth(bool value) private pure returns (string memory) {
        return value ? "true" : "false";
    }
}
