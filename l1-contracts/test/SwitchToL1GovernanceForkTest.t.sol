// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {IProtocolUpgradeHandler} from "../src/interfaces/IProtocolUpgradeHandler.sol";
import {ProtocolUpgradeHandler} from "../src/ProtocolUpgradeHandler.sol";
import {
  ProtocolUpgradeHandlerStateCheck,
  IProtocolUpgradeHandlerRoles
} from "../src/ProtocolUpgradeHandlerStateCheck.sol";

import {MainnetSwitchToL1Governance} from "../scripts/MainnetSwitchToL1Governance.s.sol";
import {
  SwitchToL1GovernanceDeployedContracts,
  ILegacyProtocolUpgradeHandler
} from "../scripts/SwitchToL1Governance.s.sol";

// Inside the `script-out` directory that `fs_permissions` lets scripts write to.
string constant SWITCH_TO_L1_GOVERNANCE_OUTPUT = "./script-out/switch-to-l1-governance-fork-test.toml";

/// @dev MainnetSwitchToL1Governance with the L1 Protocol Governor and the output path set by the test rather than by
/// environment variables: an environment variable is process-wide, so setting it would also change the inputs of the
/// scripts of concurrently running tests.
contract MainnetSwitchToL1GovernanceForTest is MainnetSwitchToL1Governance {
  address internal immutable L1_PROTOCOL_GOVERNOR;
  string internal outputPath;

  constructor(address _l1ProtocolGovernor, string memory _outputPath) {
    L1_PROTOCOL_GOVERNOR = _l1ProtocolGovernor;
    outputPath = _outputPath;
  }

  function _l1ProtocolGovernor() internal view override returns (address) {
    return L1_PROTOCOL_GOVERNOR;
  }

  function _outputPath() internal view override returns (string memory) {
    return outputPath;
  }
}

/// @dev Verifies the switch to the L1 protocol governance against a mainnet fork (`--fork-url <L1_MAINNET_RPC>`):
/// runs the MainnetSwitchToL1Governance script, passes the generated Call[] through the regular upgrade flow of the
/// current ProtocolUpgradeHandler and checks the resulting system state. Only the L2 -> L1 message proof of the
/// current `startUpgrade` is skipped, the switch is registered by writing its creation timestamp directly.
///
/// An OpenZeppelin TimelockController stands in for the L1 Protocol Timelock, with a single address as its proposer
/// and executor in place of the L1 Veto Governor.
contract SwitchToL1GovernanceForkTest is Test {
  address constant PROTOCOL_UPGRADE_HANDLER = 0xE30Dca3047B37dc7d88849dE4A4Dc07937ad5Ab3;
  address constant PROTOCOL_UPGRADE_HANDLER_PROXY_ADMIN = 0x1e4c534e7ce1FF5621Ea506D99b367D7d8EFbE3e;
  // The L2 Protocol Timelock on Era, whose L2 -> L1 messages start upgrades before the switch.
  address constant L2_PROTOCOL_GOVERNOR = 0x085b8B6407f150D62adB1EF926F7f304600ec714;

  // EIP-1967 implementation slot.
  bytes32 constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
  // `ProtocolUpgradeHandler.upgradeStatus` mapping slot (`forge inspect ProtocolUpgradeHandler storageLayout`).
  uint256 constant UPGRADE_STATUS_SLOT = 3;
  // Mainnet `STANDARD_LEGAL_VETO_PERIOD` and `UPGRADE_DELAY_PERIOD` of the ProtocolUpgradeHandler.
  uint256 constant LEGAL_VETO_PERIOD = 3 days;
  uint256 constant UPGRADE_DELAY_PERIOD = 1 days;
  // L1Messenger system contract on Era, the target of the ZIP action.
  address constant L1_MESSENGER = 0x0000000000000000000000000000000000008008;

  ProtocolUpgradeHandler handler;
  MainnetSwitchToL1Governance script;

  TimelockController l1ProtocolTimelock;
  address l1VetoGovernor;

  address currentImplementation;
  address securityCouncil;
  address zkFoundation;
  address emergencyUpgradeBoard;

  address newImplementation;
  address stateCheck;

  /// @dev Needs a mainnet fork (`--fork-url <L1_MAINNET_RPC>`), the tests are reported as skipped without one.
  modifier onlyMainnet() {
    vm.skip(block.chainid != 1);
    _;
  }

  function setUp() external onlyMainnet {
    handler = ProtocolUpgradeHandler(payable(PROTOCOL_UPGRADE_HANDLER));
    currentImplementation = address(uint160(uint256(vm.load(PROTOCOL_UPGRADE_HANDLER, IMPLEMENTATION_SLOT))));
    // The switch builds on the Guardians removal (ZIP-19) and can only run once.
    try handler.zkFoundation() returns (address _zkFoundation) {
      zkFoundation = _zkFoundation;
    } catch {
      vm.skip(true);
    }
    try ProtocolUpgradeHandler(payable(currentImplementation)).L1_PROTOCOL_GOVERNOR() returns (address) {
      vm.skip(true);
    } catch {}
    securityCouncil = handler.securityCouncil();
    emergencyUpgradeBoard = handler.emergencyUpgradeBoard();

    l1VetoGovernor = makeAddr("L1 Veto Governor");
    address[] memory roleHolders = new address[](1);
    roleHolders[0] = l1VetoGovernor;
    l1ProtocolTimelock = new TimelockController(0, roleHolders, roleHolders, address(0));

    script = _newScript("");
    script.run();

    SwitchToL1GovernanceDeployedContracts memory deployed = script.getDeployedAddresses();
    newImplementation = deployed.protocolUpgradeHandlerImpl;
    stateCheck = deployed.stateCheck;
  }

  function _newScript(string memory _outputPath) internal returns (MainnetSwitchToL1Governance) {
    return new MainnetSwitchToL1GovernanceForTest(address(l1ProtocolTimelock), _outputPath);
  }

  function _switchProposal() internal view returns (IProtocolUpgradeHandler.UpgradeProposal memory) {
    return IProtocolUpgradeHandler.UpgradeProposal({
      calls: script.getGeneratedCalls(), salt: bytes32(0), executor: address(0)
    });
  }

  function _emptyProposal(bytes32 _salt) internal pure returns (IProtocolUpgradeHandler.UpgradeProposal memory) {
    return IProtocolUpgradeHandler.UpgradeProposal({
      calls: new IProtocolUpgradeHandler.Call[](0), salt: _salt, executor: address(0)
    });
  }

  /// @dev Registers the upgrade as if the current `startUpgrade` had verified the L2 -> L1 message.
  function _registerUpgrade(bytes32 _id) internal {
    bytes32 statusSlot = keccak256(abi.encode(_id, UPGRADE_STATUS_SLOT));
    // `creationTimestamp` is the lowest packed field of `UpgradeStatus`.
    vm.store(PROTOCOL_UPGRADE_HANDLER, statusSlot, bytes32(block.timestamp));
    assertEq(uint8(handler.upgradeState(_id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));
  }

  /// @dev Lets the Security Council approve a started upgrade and waits until it is ready.
  function _approveAndWait(bytes32 _id) internal {
    vm.warp(block.timestamp + LEGAL_VETO_PERIOD);
    assertEq(uint8(handler.upgradeState(_id)), uint8(IProtocolUpgradeHandler.UpgradeState.Waiting));

    vm.prank(handler.securityCouncil());
    handler.approveUpgradeSecurityCouncil(_id);

    vm.warp(block.timestamp + UPGRADE_DELAY_PERIOD);
    assertEq(uint8(handler.upgradeState(_id)), uint8(IProtocolUpgradeHandler.UpgradeState.Ready));
  }

  function _executeSwitch() internal {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _switchProposal();
    bytes32 id = keccak256(abi.encode(proposal));
    _registerUpgrade(id);
    _approveAndWait(id);
    handler.execute(proposal);
  }

  function test_MainnetForkCurrentHandlerStartsUpgradesFromL2() external onlyMainnet {
    assertEq(ILegacyProtocolUpgradeHandler(currentImplementation).L2_PROTOCOL_GOVERNOR(), L2_PROTOCOL_GOVERNOR);
    assertEq(ILegacyProtocolUpgradeHandler(currentImplementation).ERA_CHAIN_ID(), 324);
  }

  function test_MainnetForkGeneratedCalls() external onlyMainnet {
    IProtocolUpgradeHandler.Call[] memory calls = script.getGeneratedCalls();
    assertEq(calls.length, 2);

    assertEq(calls[0].target, stateCheck);
    assertEq(
      calls[0].data,
      abi.encodeCall(
        ProtocolUpgradeHandlerStateCheck.checkRoles,
        (IProtocolUpgradeHandlerRoles(PROTOCOL_UPGRADE_HANDLER), securityCouncil, emergencyUpgradeBoard)
      )
    );
    assertEq(calls[1].target, PROTOCOL_UPGRADE_HANDLER_PROXY_ADMIN);
    assertEq(
      calls[1].data,
      abi.encodeCall(
        ProxyAdmin.upgradeAndCall,
        (ITransparentUpgradeableProxy(PROTOCOL_UPGRADE_HANDLER), newImplementation, bytes(""))
      )
    );
    for (uint256 i = 0; i < calls.length; i++) {
      assertEq(calls[i].value, 0);
    }
  }

  function test_MainnetForkHandlerUpgraded() external onlyMainnet {
    ProtocolUpgradeHandler previous = ProtocolUpgradeHandler(payable(currentImplementation));
    _executeSwitch();

    assertEq(address(uint160(uint256(vm.load(PROTOCOL_UPGRADE_HANDLER, IMPLEMENTATION_SLOT)))), newImplementation);
    assertEq(handler.L1_PROTOCOL_GOVERNOR(), address(l1ProtocolTimelock));

    // Roles are unchanged.
    assertEq(handler.securityCouncil(), securityCouncil);
    assertEq(handler.zkFoundation(), zkFoundation);
    assertEq(handler.emergencyUpgradeBoard(), emergencyUpgradeBoard);
    assertEq(ProxyAdmin(PROTOCOL_UPGRADE_HANDLER_PROXY_ADMIN).owner(), PROTOCOL_UPGRADE_HANDLER);

    // The other immutables are copied from the previous implementation.
    assertEq(address(handler.ERA_CHAIN_TYPE_MANAGER()), address(previous.ERA_CHAIN_TYPE_MANAGER()));
    assertEq(address(handler.ZKSYNC_OS_CHAIN_TYPE_MANAGER()), address(previous.ZKSYNC_OS_CHAIN_TYPE_MANAGER()));
    assertEq(address(handler.BRIDGE_HUB()), address(previous.BRIDGE_HUB()));
    assertEq(address(handler.L1_NULLIFIER()), address(previous.L1_NULLIFIER()));
    assertEq(address(handler.L1_ASSET_ROUTER()), address(previous.L1_ASSET_ROUTER()));
    assertEq(address(handler.L1_NATIVE_TOKEN_VAULT()), address(previous.L1_NATIVE_TOKEN_VAULT()));
    assertEq(address(handler.CHAIN_ASSET_HANDLER()), address(previous.CHAIN_ASSET_HANDLER()));
  }

  function test_MainnetForkL1GovernorUpgradeLifecycle() external onlyMainnet {
    _executeSwitch();

    // An upgrade that passed the L1 protocol governance goes through the unchanged state machine.
    IProtocolUpgradeHandler.Call[] memory calls = new IProtocolUpgradeHandler.Call[](1);
    calls[0] = IProtocolUpgradeHandler.Call({
      target: PROTOCOL_UPGRADE_HANDLER,
      value: 0,
      data: abi.encodeCall(ProtocolUpgradeHandler.updateZkFoundation, (makeAddr("new ZK Foundation")))
    });
    IProtocolUpgradeHandler.UpgradeProposal memory proposal =
      IProtocolUpgradeHandler.UpgradeProposal({calls: calls, salt: bytes32(0), executor: address(0)});
    bytes32 id = keccak256(abi.encode(proposal));

    // Started the way the L1 Veto Governor does: through the L1 Protocol Timelock.
    bytes memory startUpgradeCall = abi.encodeCall(IProtocolUpgradeHandler.startUpgrade, (proposal));
    vm.startPrank(l1VetoGovernor);
    l1ProtocolTimelock.schedule(PROTOCOL_UPGRADE_HANDLER, 0, startUpgradeCall, bytes32(0), bytes32(0), 0);
    vm.expectEmit(true, false, false, true, PROTOCOL_UPGRADE_HANDLER);
    emit IProtocolUpgradeHandler.UpgradeStarted(id, proposal);
    l1ProtocolTimelock.execute(PROTOCOL_UPGRADE_HANDLER, 0, startUpgradeCall, bytes32(0), bytes32(0));
    vm.stopPrank();
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));

    _approveAndWait(id);
    handler.execute(proposal);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Done));
    assertEq(handler.zkFoundation(), makeAddr("new ZK Foundation"));
  }

  function test_MainnetForkRevertWhen_StartUpgradeNotFromL1Governor() external onlyMainnet {
    _executeSwitch();
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(keccak256("not from L1"));

    address[4] memory callers = [address(this), L2_PROTOCOL_GOVERNOR, l1VetoGovernor, securityCouncil];
    for (uint256 i = 0; i < callers.length; i++) {
      vm.prank(callers[i]);
      vm.expectRevert("Only L1 Protocol Governor is allowed to call this function");
      handler.startUpgrade(proposal);
    }
  }

  function test_MainnetForkRevertWhen_StartUpgradeWithL2MessageProof() external onlyMainnet {
    _executeSwitch();
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(keccak256("from L2"));

    // The L2 -> L1 message entrypoint no longer exists.
    (bool success,) = PROTOCOL_UPGRADE_HANDLER.call(
      abi.encodeWithSignature(
        "startUpgrade(uint256,uint256,uint16,bytes32[],((address,uint256,bytes)[],address,bytes32))",
        uint256(0),
        uint256(0),
        uint16(0),
        new bytes32[](0),
        proposal
      )
    );
    assertFalse(success);
    assertEq(
      uint8(handler.upgradeState(keccak256(abi.encode(proposal)))), uint8(IProtocolUpgradeHandler.UpgradeState.None)
    );
  }

  function test_MainnetForkInFlightUpgradeSurvives() external onlyMainnet {
    // An upgrade started from an L2 -> L1 message before the switch...
    IProtocolUpgradeHandler.UpgradeProposal memory inFlight = _emptyProposal(keccak256("in flight"));
    bytes32 inFlightId = keccak256(abi.encode(inFlight));
    _registerUpgrade(inFlightId);
    (uint48 creationTimestamp,,,,) = handler.upgradeStatus(inFlightId);

    _executeSwitch();

    // ...keeps its creation timestamp and can still be approved and executed.
    (uint48 creationTimestampAfter,,,,) = handler.upgradeStatus(inFlightId);
    assertEq(creationTimestampAfter, creationTimestamp);
    assertEq(uint8(handler.upgradeState(inFlightId)), uint8(IProtocolUpgradeHandler.UpgradeState.Waiting));
    vm.prank(securityCouncil);
    handler.approveUpgradeSecurityCouncil(inFlightId);
    vm.warp(block.timestamp + UPGRADE_DELAY_PERIOD);
    handler.execute(inFlight);
    assertEq(uint8(handler.upgradeState(inFlightId)), uint8(IProtocolUpgradeHandler.UpgradeState.Done));

    // The L1 Protocol Governor can't start it again.
    vm.prank(address(l1ProtocolTimelock));
    vm.expectRevert("Upgrade with this id already exists");
    handler.startUpgrade(inFlight);
  }

  function test_MainnetForkEmergencyUpgradeAfterSwitch() external onlyMainnet {
    _executeSwitch();

    IProtocolUpgradeHandler.UpgradeProposal memory proposal = IProtocolUpgradeHandler.UpgradeProposal({
      calls: new IProtocolUpgradeHandler.Call[](0), salt: keccak256("emergency"), executor: emergencyUpgradeBoard
    });
    vm.prank(emergencyUpgradeBoard);
    handler.executeEmergencyUpgrade(proposal);
    assertEq(
      uint8(handler.upgradeState(keccak256(abi.encode(proposal)))), uint8(IProtocolUpgradeHandler.UpgradeState.Done)
    );
  }

  function test_MainnetForkRevertWhen_ReinitializedAfterSwitch() external onlyMainnet {
    _executeSwitch();

    vm.expectRevert(Initializable.InvalidInitialization.selector);
    handler.initialize(address(1), address(2), address(3));
  }

  function test_MainnetForkRevertWhen_RolesChangedBeforeExecution() external onlyMainnet {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _switchProposal();
    bytes32 id = keccak256(abi.encode(proposal));
    _registerUpgrade(id);
    _approveAndWait(id);

    // E.g. an emergency upgrade rotated the Security Council after the switch was proposed.
    vm.prank(PROTOCOL_UPGRADE_HANDLER);
    handler.updateSecurityCouncil(makeAddr("another Security Council"));

    vm.expectRevert("Unexpected Security Council");
    handler.execute(proposal);
    assertEq(address(uint160(uint256(vm.load(PROTOCOL_UPGRADE_HANDLER, IMPLEMENTATION_SLOT)))), currentImplementation);
  }

  function test_MainnetForkRevertWhen_ScriptRunsAfterSwitch() external onlyMainnet {
    _executeSwitch();

    MainnetSwitchToL1Governance postSwitchScript = _newScript("");
    vm.expectRevert("The handler already starts upgrades from L1");
    postSwitchScript.run();
  }

  function test_MainnetForkRevertWhen_L1GovernorIsNotAContract() external onlyMainnet {
    MainnetSwitchToL1Governance badScript = new MainnetSwitchToL1GovernanceForTest(makeAddr("EOA"), "");
    vm.expectRevert("L1 Protocol Governor must be a contract");
    badScript.run();
  }

  function test_MainnetForkScriptOutput() external onlyMainnet {
    _newScript(SWITCH_TO_L1_GOVERNANCE_OUTPUT).run();
    string memory toml = vm.readFile(SWITCH_TO_L1_GOVERNANCE_OUTPUT);
    vm.removeFile(SWITCH_TO_L1_GOVERNANCE_OUTPUT);

    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _switchProposal();
    assertEq(vm.parseTomlAddress(toml, ".new_puh_impl"), newImplementation);
    assertEq(vm.parseTomlAddress(toml, ".state_check"), stateCheck);
    assertEq(vm.parseTomlAddress(toml, ".l1_protocol_governor"), address(l1ProtocolTimelock));
    assertEq(vm.parseTomlBytes(toml, ".governance_calls"), abi.encode(proposal.calls));
    assertEq(vm.parseTomlAddress(toml, ".zip_target"), L1_MESSENGER);
    assertEq(vm.parseTomlBytes(toml, ".zip_calldata"), abi.encodeWithSignature("sendToL1(bytes)", abi.encode(proposal)));
    assertEq(vm.parseTomlBytes32(toml, ".upgrade_id"), keccak256(abi.encode(proposal)));
  }
}
