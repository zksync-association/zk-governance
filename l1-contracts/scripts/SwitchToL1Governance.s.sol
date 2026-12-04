// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import "forge-std/Script.sol";
import {console2} from "forge-std/Test.sol";

import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ProtocolUpgradeHandler} from "../src/ProtocolUpgradeHandler.sol";
import {TestnetProtocolUpgradeHandler} from "../src/TestnetProtocolUpgradeHandler.sol";
import {
    ProtocolUpgradeHandlerStateCheck,
    IProtocolUpgradeHandlerRoles
} from "../src/ProtocolUpgradeHandlerStateCheck.sol";
import {IProtocolUpgradeHandler} from "../src/interfaces/IProtocolUpgradeHandler.sol";

/// @dev Getters of the ProtocolUpgradeHandler implementation that starts upgrades from L2 messages.
interface ILegacyProtocolUpgradeHandler {
    function L2_PROTOCOL_GOVERNOR() external view returns (address);

    function ERA_CHAIN_ID() external view returns (uint256);
}

/// @dev The state of the ProtocolUpgradeHandler the switch is built against, read from the proxy.
struct SwitchToL1GovernanceHandlerState {
    address proxyAdmin;
    /// @dev The new implementation copies its constructor arguments (immutables) from it.
    address implementation;
    /// @dev The L2 Protocol Timelock whose L2 -> L1 messages the current implementation accepts.
    address l2ProtocolGovernor;
    /// @dev The generated proposal reverts unless the handler still holds these roles.
    address securityCouncil;
    address emergencyUpgradeBoard;
}

struct SwitchToL1GovernanceDeployedContracts {
    address protocolUpgradeHandlerImpl;
    address stateCheck;
}

/// @title SwitchToL1Governance
/// @notice Base script for moving the start of protocol upgrades from the L2 protocol governance (an L2 -> L1 message
/// of the L2 Protocol Timelock, proven in `startUpgrade`) to the L1 protocol governance (a call of the L1 Protocol
/// Governor, the L1 Protocol Timelock):
/// 1. Deploys (via CREATE2)
///    - the new ProtocolUpgradeHandler implementation, whose `startUpgrade` only accepts calls of the L1 Protocol
///      Governor. Every other immutable is copied from the current implementation,
///    - the ProtocolUpgradeHandlerStateCheck helper (already deployed on mainnet with the default salt).
/// 2. Generates the Call[] for the ProtocolUpgradeHandler that
///    - checks that the handler roles are the ones the proposal was built against,
///    - upgrades the ProtocolUpgradeHandler proxy to the new implementation.
///
/// Nothing else changes: the roles, the upgrade state machine and the upgrades already started stay as they are.
///
/// The generated Call[] must be executed by the ProtocolUpgradeHandler itself. It is the last protocol upgrade
/// proposal (ZIP) that goes through the L2 protocol governance: the L2 Protocol Timelock sends it to L1 with the
/// L1Messenger and the current implementation starts it from the L2 -> L1 message.
///
/// Inputs:
///   L1_PROTOCOL_GOVERNOR - the L1 Protocol Timelock, the only address that can start an upgrade after the switch
/// Optional env vars:
///   CREATE2_FACTORY    - CREATE2 deployer, defaults to the deterministic deployment proxy
///   CREATE2_SALT       - CREATE2 salt, defaults to zero
///   DEPLOY_OUTPUT_TOML - path to write the deployed addresses and the encoded Call[] to
contract SwitchToL1Governance is Script {
    address internal constant DETERMINISTIC_DEPLOYMENT_PROXY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// @dev L1Messenger system contract on Era, used by the ZIP to send the proposal to L1.
    address internal constant L1_MESSENGER = 0x0000000000000000000000000000000000008008;

    /// @dev EIP-1967 admin slot, `bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)`.
    bytes32 internal constant PROXY_ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    /// @dev EIP-1967 implementation slot, `bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)`.
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    SwitchToL1GovernanceDeployedContracts internal deployedAddresses;
    IProtocolUpgradeHandler.Call[] internal generatedCalls;

    function getDeployedAddresses() public view returns (SwitchToL1GovernanceDeployedContracts memory) {
        return deployedAddresses;
    }

    function getGeneratedCalls() public view returns (IProtocolUpgradeHandler.Call[] memory) {
        return generatedCalls;
    }

    /// @notice Main function.
    /// @param _protocolUpgradeHandler The ProtocolUpgradeHandler proxy.
    /// @param _useTestnetHandler Whether to deploy the TestnetProtocolUpgradeHandler (zero legal veto / delay periods).
    function runSwitchToL1Governance(address _protocolUpgradeHandler, bool _useTestnetHandler) internal {
        address l1ProtocolGovernor = _l1ProtocolGovernor();
        require(l1ProtocolGovernor.code.length != 0, "L1 Protocol Governor must be a contract");

        SwitchToL1GovernanceHandlerState memory state = _readHandlerState(_protocolUpgradeHandler);

        console2.log("=== Current System State ===");
        console2.log("ProtocolUpgradeHandler:", _protocolUpgradeHandler);
        console2.log("ProtocolUpgradeHandler ProxyAdmin:", state.proxyAdmin);
        console2.log("ProtocolUpgradeHandler implementation:", state.implementation);
        console2.log("L2 Protocol Governor (stops starting upgrades):", state.l2ProtocolGovernor);
        console2.log("SecurityCouncil:", state.securityCouncil);
        console2.log("EmergencyUpgradeBoard:", state.emergencyUpgradeBoard);
        console2.log("");
        console2.log("L1 Protocol Governor (starts upgrades):", l1ProtocolGovernor);

        bytes32 salt = vm.envOr("CREATE2_SALT", bytes32(0));

        address newImplementation = deployViaCreate2(
            _implementationCreationCode(state.implementation, l1ProtocolGovernor, _useTestnetHandler), salt
        );
        address stateCheck = deployViaCreate2(type(ProtocolUpgradeHandlerStateCheck).creationCode, salt);

        deployedAddresses =
            SwitchToL1GovernanceDeployedContracts({protocolUpgradeHandlerImpl: newImplementation, stateCheck: stateCheck});

        console2.log("");
        console2.log("=== Deployed Contracts ===");
        console2.log("New ProtocolUpgradeHandler implementation:", newImplementation);
        console2.log("ProtocolUpgradeHandlerStateCheck:", stateCheck);

        // Generate the Call[] that the ProtocolUpgradeHandler must execute
        IProtocolUpgradeHandler.Call[] memory calls = new IProtocolUpgradeHandler.Call[](2);

        calls[0] = IProtocolUpgradeHandler.Call({
            target: stateCheck,
            value: 0,
            data: abi.encodeCall(
                ProtocolUpgradeHandlerStateCheck.checkRoles,
                (
                    IProtocolUpgradeHandlerRoles(_protocolUpgradeHandler),
                    state.securityCouncil,
                    state.emergencyUpgradeBoard
                )
            )
        });

        // No re-initialization: the proxy is already initialized at the version of `initialize` and the switch
        // keeps every role.
        calls[1] = IProtocolUpgradeHandler.Call({
            target: state.proxyAdmin,
            value: 0,
            data: abi.encodeCall(
                ProxyAdmin.upgradeAndCall,
                (ITransparentUpgradeableProxy(_protocolUpgradeHandler), newImplementation, bytes(""))
            )
        });

        delete generatedCalls;
        for (uint256 i = 0; i < calls.length; i++) {
            generatedCalls.push(calls[i]);
        }

        bytes memory encodedCalls = abi.encode(calls);

        // The ZIP sends the proposal to L1 via the L1Messenger, which the current ProtocolUpgradeHandler then reads in
        // `startUpgrade`. Same shape as the previous ZIPs: anyone can execute it (no executor) and the salt is zero.
        IProtocolUpgradeHandler.UpgradeProposal memory proposal =
            IProtocolUpgradeHandler.UpgradeProposal({calls: calls, executor: address(0), salt: bytes32(0)});
        bytes memory l2Calldata = abi.encodeWithSignature("sendToL1(bytes)", abi.encode(proposal));
        bytes32 upgradeId = keccak256(abi.encode(proposal));

        console2.log("");
        console2.log("=== Upgrade Calls for ProtocolUpgradeHandler ===");
        console2.log("Call[0]: checkRoles ->", stateCheck);
        console2.log("Call[1]: ProxyAdmin.upgradeAndCall ->", newImplementation);
        console2.log("");
        console2.log("abi.encode(Call[]):");
        console2.logBytes(encodedCalls);
        console2.log("");
        console2.log("=== ZIP (L2 Protocol Timelock action) ===");
        console2.log("target:", L1_MESSENGER);
        console2.log("value: 0");
        console2.log("calldata:");
        console2.logBytes(l2Calldata);
        console2.log("Upgrade id (ProtocolUpgradeHandler):");
        console2.logBytes32(upgradeId);

        _writeOutput(newImplementation, stateCheck, l1ProtocolGovernor, encodedCalls, l2Calldata, upgradeId);
    }

    /// @dev The L1 Protocol Governor of the new implementation.
    function _l1ProtocolGovernor() internal view virtual returns (address) {
        return vm.envAddress("L1_PROTOCOL_GOVERNOR");
    }

    /// @dev Reads the state the switch is built against from the proxy and cross-checks it.
    function _readHandlerState(address _protocolUpgradeHandler)
        internal
        view
        returns (SwitchToL1GovernanceHandlerState memory state)
    {
        ProtocolUpgradeHandler handler = ProtocolUpgradeHandler(payable(_protocolUpgradeHandler));
        // The Guardians removal implementation exposes `zkFoundation()` in place of `guardians()`.
        try handler.zkFoundation() returns (address) {}
        catch {
            revert("The Guardians must be removed from the handler first");
        }

        state.implementation = address(uint160(uint256(vm.load(_protocolUpgradeHandler, IMPLEMENTATION_SLOT))));
        try ProtocolUpgradeHandler(payable(state.implementation)).L1_PROTOCOL_GOVERNOR() returns (address) {
            revert("The handler already starts upgrades from L1");
        } catch {}
        state.l2ProtocolGovernor = ILegacyProtocolUpgradeHandler(state.implementation).L2_PROTOCOL_GOVERNOR();

        state.proxyAdmin = address(uint160(uint256(vm.load(_protocolUpgradeHandler, PROXY_ADMIN_SLOT))));
        require(
            ProxyAdmin(state.proxyAdmin).owner() == _protocolUpgradeHandler, "ProxyAdmin must be owned by the handler"
        );

        state.securityCouncil = handler.securityCouncil();
        state.emergencyUpgradeBoard = handler.emergencyUpgradeBoard();
    }

    /// @dev The new implementation keeps every immutable of the current one, except the L2 Protocol Governor and the
    /// Era chain ID: both were only needed to prove the L2 -> L1 message.
    function _implementationCreationCode(
        address _currentImplementation,
        address _l1ProtocolGovernor,
        bool _useTestnetHandler
    ) internal view returns (bytes memory) {
        ProtocolUpgradeHandler currentImplementation = ProtocolUpgradeHandler(payable(_currentImplementation));
        bytes memory constructorArgs = abi.encode(
            _l1ProtocolGovernor,
            currentImplementation.ERA_CHAIN_TYPE_MANAGER(),
            currentImplementation.ZKSYNC_OS_CHAIN_TYPE_MANAGER(),
            currentImplementation.BRIDGE_HUB(),
            currentImplementation.L1_NULLIFIER(),
            currentImplementation.L1_ASSET_ROUTER(),
            currentImplementation.L1_NATIVE_TOKEN_VAULT(),
            currentImplementation.CHAIN_ASSET_HANDLER()
        );
        bytes memory creationCode = _useTestnetHandler
            ? type(TestnetProtocolUpgradeHandler).creationCode
            : type(ProtocolUpgradeHandler).creationCode;
        return abi.encodePacked(creationCode, constructorArgs);
    }

    function deployViaCreate2(bytes memory _bytecode, bytes32 _salt) internal returns (address) {
        require(_bytecode.length != 0, "Bytecode is not set");
        address factory = vm.envOr("CREATE2_FACTORY", DETERMINISTIC_DEPLOYMENT_PROXY);
        address contractAddress = vm.computeCreate2Address(_salt, keccak256(_bytecode), factory);
        if (contractAddress.code.length != 0) {
            return contractAddress;
        }
        vm.broadcast();
        (bool success, bytes memory data) = factory.call(abi.encodePacked(_salt, _bytecode));
        require(
            success && bytesToAddress(data) == contractAddress && contractAddress.code.length != 0,
            "Failed to deploy contract via create2"
        );
        return contractAddress;
    }

    function bytesToAddress(bytes memory data) internal pure returns (address addr) {
        require(data.length >= 20, "Invalid address data");
        assembly {
            addr := mload(add(data, 20))
        }
    }

    /// @dev Where to write the output TOML, nothing is written when empty.
    function _outputPath() internal view virtual returns (string memory) {
        return vm.envOr("DEPLOY_OUTPUT_TOML", string(""));
    }

    function _writeOutput(
        address _newImplementation,
        address _stateCheck,
        address _l1ProtocolGovernor,
        bytes memory _encodedCalls,
        bytes memory _l2Calldata,
        bytes32 _upgradeId
    ) internal {
        string memory outPath = _outputPath();
        if (bytes(outPath).length == 0) {
            return;
        }
        vm.serializeAddress("deploy", "new_puh_impl", _newImplementation);
        vm.serializeAddress("deploy", "state_check", _stateCheck);
        vm.serializeAddress("deploy", "l1_protocol_governor", _l1ProtocolGovernor);
        vm.serializeBytes("deploy", "governance_calls", _encodedCalls);
        vm.serializeAddress("deploy", "zip_target", L1_MESSENGER);
        vm.serializeBytes("deploy", "zip_calldata", _l2Calldata);
        string memory toml = vm.serializeBytes32("deploy", "upgrade_id", _upgradeId);
        // `fs_permissions` only allows writes inside `script-out`, which a fresh checkout doesn't have.
        vm.createDir("./script-out", true);
        vm.writeToml(toml, outPath);
    }
}
