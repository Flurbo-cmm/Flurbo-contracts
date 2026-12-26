// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {DeployJointBook} from "../script/DeployJointBook.s.sol";
import {HybridPilotResolver as R} from "../src/HybridPilotResolver.sol";

interface JointScriptVm {
    function warp(uint256) external;
}

contract JointDeploymentHarness is DeployJointBook {
    function check(address creator, R.Config memory c, Plan memory p) external view {
        checkConfig(creator, c, p);
    }

    function read(string memory prepared) external view returns (Plan memory) {
        return readPlan(prepared);
    }
}

contract DeployJointBookTest {
    JointScriptVm private constant vm = JointScriptVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant AUSD = 0xa9012a055bd4e0eDfF8Ce09f960291C09D5322dC;
    address private constant CREATOR = address(0xA11CE);
    uint256 private constant NOW = 1_798_300_000;
    string private constant HEAD = '{"feeBps":400,"liquidityAtoms":"100000000","order":';
    string private constant TABLE =
        '["160943791","95551145","0","122377543","0","33647224","0","152605630"]';

    JointDeploymentHarness private script;

    function setUp() public {
        vm.warp(NOW);
        script = new JointDeploymentHarness();
    }

    function config(uint256 closesIn, uint256 questions) private pure returns (R.Config memory c) {
        c.collateral = AUSD;
        c.closesAt = uint64(NOW + closesIn);
        c.eventHashes = new bytes32[](questions);
        c.proposer = address(0xB0B);
        c.relay = address(0xCAFE);
    }

    function plan(uint256 questions) private pure returns (DeployJointBook.Plan memory p) {
        p.depth = 100e6;
        p.feeBps = 400;
        p.order = new uint8[](questions);
        p.shape = new uint32[](1);
    }

    function refused(R.Config memory c, DeployJointBook.Plan memory p) private view returns (bool) {
        try script.check(CREATOR, c, p) {
            return false;
        } catch Error(string memory reason) {
            return keccak256(bytes(reason)) == keccak256("invalid joint configuration");
        }
    }

    function unreadable(string memory prepared) private view returns (bool) {
        try script.read(prepared) returns (DeployJointBook.Plan memory) {
            return false;
        } catch {
            return true;
        }
    }

    function testAcceptsFourToEightQuestions() public view {
        script.check(CREATOR, config(2 hours, 4), plan(4));
        script.check(CREATOR, config(30 days, 8), plan(8));
        assert(refused(config(2 hours, 3), plan(3)));
        assert(refused(config(2 hours, 9), plan(9)));
        // One place in the order for every question.
        assert(refused(config(2 hours, 5), plan(4)));
    }

    function testKeepsTheLimitsOfTodaysPools() public view {
        assert(refused(config(1 hours, 4), plan(4)));
        assert(refused(config(30 days + 1, 4), plan(4)));
        DeployJointBook.Plan memory p = plan(4);
        p.depth = 10e6 - 1;
        assert(refused(config(1 days, 4), p));
        p.depth = 1e12 + 1;
        assert(refused(config(1 days, 4), p));
        p = plan(4);
        p.feeBps = 99;
        assert(refused(config(1 days, 4), p));
        p.feeBps = 2001;
        assert(refused(config(1 days, 4), p));
    }

    function testThreeDifferentWallets() public view {
        R.Config memory c = config(1 days, 4);
        c.relay = c.proposer;
        assert(refused(c, plan(4)));
        c = config(1 days, 4);
        c.proposer = CREATOR;
        assert(refused(c, plan(4)));
        c = config(1 days, 4);
        c.relay = CREATOR;
        assert(refused(c, plan(4)));
        c = config(1 days, 4);
        c.collateral = address(1);
        assert(refused(c, plan(4)));
    }

    function testReadsThePreparedBook() public view {
        DeployJointBook.Plan memory p = script.read(
            string.concat(HEAD, '[1,2,3,0],"shape":[7,9],"opening":[{"scope":7,"values":', TABLE, "}]}")
        );
        assert(p.depth == 100e6 && p.feeBps == 400);
        assert(p.order.length == 4 && p.order[0] == 1 && p.order[1] == 2 && p.order[2] == 3 && p.order[3] == 0);
        assert(p.shape.length == 2 && p.shape[0] == 7 && p.shape[1] == 9);
        assert(p.opening.length == 1 && p.opening[0].scope == 7 && p.opening[0].values.length == 8);
        assert(p.opening[0].values[0] == 160943791 && p.opening[0].values[2] == 0);
        assert(p.opening[0].values[7] == 152605630);
    }

    function testReadsSeveralOpeningsOrNone() public view {
        DeployJointBook.Plan memory p =
            script.read(string.concat(HEAD, '[0,1,2,3],"shape":[3,12],"opening":[]}'));
        assert(p.opening.length == 0);
        p = script.read(
            string.concat(
                HEAD,
                '[0,1,2,3],"shape":[3,12],"opening":[{"scope":12,"values":["1","0","2","3"]},',
                '{"scope":3,"values":["0","4","5","6"]}]}'
            )
        );
        assert(p.opening.length == 2 && p.opening[0].scope == 12 && p.opening[1].scope == 3);
        assert(p.opening[0].values[3] == 3 && p.opening[1].values[1] == 4);
    }

    /// @dev Cut off silently, 260 would become question 4.
    function testRefusesNumbersThatDoNotFit() public view {
        assert(unreadable(string.concat(HEAD, '[0,1,2,260],"shape":[15],"opening":[]}')));
        assert(unreadable(string.concat(HEAD, '[0,1,2,3],"shape":[4294967299],"opening":[]}')));
        assert(
            unreadable(
                string.concat(
                    HEAD,
                    '[0,1,2,3],"shape":[3,12],"opening":[{"scope":3,"values":',
                    '["0","1","2","340282366920938463463374607431768211456"]}]}'
                )
            )
        );
        assert(unreadable('{"feeBps":400,"liquidityAtoms":"100000000","order":[0,1,2,3],"shape":[3,12]}'));
    }
}
