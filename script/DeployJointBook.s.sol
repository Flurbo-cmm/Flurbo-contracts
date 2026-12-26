// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {FactoredQuote as Q} from "../src/FactoredQuote.sol";
import {HybridPilotResolver} from "../src/HybridPilotResolver.sol";
import {JointBookPool} from "../src/JointBookPool.sol";
import {JointPricer} from "../src/JointPricer.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

interface JointDeployVm {
    function envAddress(string calldata) external returns (address);
    function exists(string calldata) external returns (bool);
    function readFile(string calldata) external view returns (string memory);
    function keyExistsJson(string calldata, string calldata) external view returns (bool);
    function parseJsonBytes(string calldata, string calldata) external pure returns (bytes memory);
    function parseJsonAddress(string calldata, string calldata) external pure returns (address);
    function parseJsonBytes32(string calldata, string calldata) external pure returns (bytes32);
    function parseJsonString(string calldata, string calldata) external pure returns (string memory);
    function parseJsonUint(string calldata, string calldata) external pure returns (uint256);
    function parseJsonUintArray(string calldata, string calldata) external pure returns (uint256[] memory);
    function toString(uint256) external pure returns (string memory);
    function startBroadcast(address) external;
    function stopBroadcast() external;
    function serializeAddress(string calldata, string calldata, address) external returns (string memory);
    function serializeBytes32(string calldata, string calldata, bytes32) external returns (string memory);
    function serializeUint(string calldata, string calldata, uint256) external returns (string memory);
    function serializeString(string calldata, string calldata, string calldata) external returns (string memory);
    function writeJson(string calldata, string calldata) external;
}

contract DeployJointBook {
    using SafeCast for uint256;

    /// @dev What a joint pool needs besides the resolver's settings.
    struct Plan {
        uint256 depth;
        uint256 feeBps;
        uint8[] order;
        uint32[] shape;
        Q.Factor[] opening;
    }

    JointDeployVm private constant vm = JointDeployVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant AUSD = 0xa9012a055bd4e0eDfF8Ce09f960291C09D5322dC;
    string private constant PREPARED = "target/deployments/joint-book-prepared.json";
    string private constant PRICER = "target/deployments/joint-pricer.json";
    string private constant OUTPUT = "target/deployments/joint-book-unverified.json";

    function run() external returns (JointBookPool pool, HybridPilotResolver resolver) {
        require(block.chainid == 10143 && !vm.exists(OUTPUT), "new Monad testnet deployment only");
        string memory prepared = vm.readFile(PREPARED);
        require(keccak256(bytes(vm.parseJsonString(prepared, ".schema")))
            == keccak256(bytes("flurbo.hybrid-prepared.v6")), "wrong preparation version");
        JointPricer pricer = JointPricer(vm.parseJsonAddress(vm.readFile(PRICER), ".pricer"));
        require(address(pricer).code.length != 0 && pricer.version() == 2, "pricer version mismatch");
        address creator = vm.envAddress("FLURBO_DEPLOYER");
        require(creator == vm.parseJsonAddress(prepared, ".creator"), "creator mismatch");
        bytes memory encoded = vm.parseJsonBytes(prepared, ".resolverConfig");
        bytes32 configHash = vm.parseJsonBytes32(prepared, ".configHash");
        require(keccak256(encoded) == configHash, "config hash mismatch");
        HybridPilotResolver.Config memory c = abi.decode(encoded, (HybridPilotResolver.Config));
        Plan memory p = readPlan(prepared);
        checkConfig(creator, c, p);
        require(IERC20Metadata(AUSD).decimals() == 6, "collateral precision mismatch");
        (pool, resolver) = deploy(creator, c, p, pricer);
        writeManifest(creator, c, p, configHash, pool, resolver);
    }

    function readPlan(string memory prepared) internal view returns (Plan memory p) {
        p.depth = vm.parseJsonUint(prepared, ".liquidityAtoms");
        p.feeBps = vm.parseJsonUint(prepared, ".feeBps");
        uint256[] memory order = vm.parseJsonUintArray(prepared, ".order");
        p.order = new uint8[](order.length);
        for (uint256 i; i < order.length; ++i) p.order[i] = order[i].toUint8();
        uint256[] memory shape = vm.parseJsonUintArray(prepared, ".shape");
        p.shape = new uint32[](shape.length);
        for (uint256 i; i < shape.length; ++i) p.shape[i] = shape[i].toUint32();
        require(vm.keyExistsJson(prepared, ".opening"), "opening missing");
        uint256 count;
        while (vm.keyExistsJson(prepared, at(count))) ++count;
        p.opening = new Q.Factor[](count);
        for (uint256 i; i < count; ++i) {
            uint256[] memory values = vm.parseJsonUintArray(prepared, string.concat(at(i), ".values"));
            p.opening[i] = Q.Factor(
                vm.parseJsonUint(prepared, string.concat(at(i), ".scope")).toUint32(), new uint128[](values.length)
            );
            for (uint256 j; j < values.length; ++j) p.opening[i].values[j] = values[j].toUint128();
        }
    }

    function at(uint256 index) private pure returns (string memory) {
        return string.concat(".opening[", vm.toString(index), "]");
    }

    function checkConfig(address creator, HybridPilotResolver.Config memory c, Plan memory p) internal view {
        require(c.collateral == AUSD && c.proposer != creator && c.relay != creator
            && c.proposer != c.relay && c.eventHashes.length >= 4 && c.eventHashes.length <= 8
            && p.order.length == c.eventHashes.length
            && c.closesAt > block.timestamp + 1 hours && c.closesAt <= block.timestamp + 30 days
            && p.depth >= 10e6 && p.depth <= 1e12 && p.feeBps >= 100 && p.feeBps <= 2000, "invalid joint configuration");
    }

    function deploy(address creator, HybridPilotResolver.Config memory c, Plan memory p, JointPricer pricer)
        private
        returns (JointBookPool pool, HybridPilotResolver resolver)
    {
        vm.startBroadcast(creator);
        resolver = new HybridPilotResolver(c);
        pool = new JointBookPool(AUSD, uint8(p.order.length), uint128(p.depth), uint16(p.feeBps), c.closesAt,
            p.order, p.shape, p.opening, address(resolver), resolver.rulesHash(), pricer);
        resolver.bindPool(address(pool));
        uint128 funding = pool.requiredFunding();
        require(IERC20Metadata(AUSD).balanceOf(creator) >= funding, "insufficient test AUSD");
        require(IERC20Metadata(AUSD).approve(address(pool), funding), "approve failed");
        pool.fund();
        require(IERC20Metadata(AUSD).approve(address(pool), 0), "approval reset failed");
        vm.stopBroadcast();
        require(pool.protocolVersion() == 6 && pool.liquidity() == p.depth && pool.feeBps() == p.feeBps
            && address(pool.pricer()) == address(pricer), "pricing mismatch");
        require(pool.sponsor() == creator, "sponsor mismatch");
        require(pool.funded() && pool.requiredCollateral() == funding, "funding mismatch");
        require(keccak256(abi.encode(pool.eliminationOrder(), pool.claimShape()))
            == keccak256(abi.encode(p.order, p.shape)), "book mismatch");
    }

    function writeManifest(
        address creator,
        HybridPilotResolver.Config memory c,
        Plan memory p,
        bytes32 configHash,
        JointBookPool pool,
        HybridPilotResolver resolver
    ) private {
        vm.serializeString("joint", "schema", "flurbo.hybrid-manifest.v6");
        vm.serializeString("joint", "status", "unverified_deployment");
        vm.serializeAddress("joint", "creator", creator);
        vm.serializeAddress("joint", "proposer", c.proposer);
        vm.serializeAddress("joint", "relay", c.relay);
        vm.serializeAddress("joint", "pool", address(pool));
        vm.serializeAddress("joint", "resolver", address(resolver));
        vm.serializeAddress("joint", "pricer", address(pool.pricer()));
        vm.serializeBytes32("joint", "draftHash", c.draftHash);
        vm.serializeBytes32("joint", "configHash", configHash);
        vm.serializeBytes32("joint", "rulesHash", resolver.rulesHash());
        vm.serializeUint("joint", "feeBps", p.feeBps);
        vm.serializeUint("joint", "liquidityAtoms", p.depth);
        vm.serializeUint("joint", "fundingAtoms", pool.requiredFunding());
        string memory output = vm.serializeUint("joint", "eventCount", p.order.length);
        vm.writeJson(output, OUTPUT);
    }
}
