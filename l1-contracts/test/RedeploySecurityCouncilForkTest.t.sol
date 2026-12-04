// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {IProtocolUpgradeHandler} from "../src/interfaces/IProtocolUpgradeHandler.sol";
import {ProtocolUpgradeHandler} from "../src/ProtocolUpgradeHandler.sol";
import {EmergencyUpgradeBoard} from "../src/EmergencyUpgradeBoard.sol";
import {SecurityCouncil} from "../src/SecurityCouncil.sol";

import {MainnetRedeploySecurityCouncil} from "../scripts/MainnetRedeploySecurityCouncil.s.sol";
import {SCRedeployedContracts} from "../scripts/RedeploySecurityCouncil.s.sol";

/// @dev Verifies the Security Council redeploy against a mainnet fork (`--fork-url <L1_MAINNET_RPC>`) that includes the
/// Guardians removal (ZIP-19, mainnet block 26455823): runs MainnetRedeploySecurityCouncil, passes the generated Call[]
/// through the regular upgrade flow of the ProtocolUpgradeHandler and checks the rotated roles. Only `startUpgrade` is
/// skipped, the upgrade is registered by writing its creation timestamp directly.
contract RedeploySecurityCouncilForkTest is Test {
  address constant PROTOCOL_UPGRADE_HANDLER = 0xE30Dca3047B37dc7d88849dE4A4Dc07937ad5Ab3;

  // `ProtocolUpgradeHandler.upgradeStatus` mapping slot (`forge inspect ProtocolUpgradeHandler storageLayout`).
  uint256 constant UPGRADE_STATUS_SLOT = 3;
  // Mainnet `STANDARD_LEGAL_VETO_PERIOD` and `UPGRADE_DELAY_PERIOD` of the ProtocolUpgradeHandler.
  uint256 constant LEGAL_VETO_PERIOD = 3 days;
  uint256 constant UPGRADE_DELAY_PERIOD = 1 days;

  ProtocolUpgradeHandler handler;
  address securityCouncil;
  address zkFoundationSafe;

  /// @dev Needs a mainnet fork (`--fork-url <L1_MAINNET_RPC>`), the tests are reported as skipped without one.
  modifier onlyMainnet() {
    vm.skip(block.chainid != 1);
    _;
  }

  function setUp() external onlyMainnet {
    handler = ProtocolUpgradeHandler(payable(PROTOCOL_UPGRADE_HANDLER));
    // The Guardians removal implementation exposes `zkFoundation()` in place of `guardians()`.
    try handler.zkFoundation() returns (address _zkFoundation) {
      zkFoundationSafe = _zkFoundation;
    } catch {
      vm.skip(true);
    }
    securityCouncil = handler.securityCouncil();
  }

  /// @dev Registers the proposal as if `startUpgrade` had been called, then lets the current Security Council approve
  /// it and waits until it is ready.
  function _passUpgrade(IProtocolUpgradeHandler.UpgradeProposal memory _proposal) internal {
    bytes32 id = keccak256(abi.encode(_proposal));
    bytes32 statusSlot = keccak256(abi.encode(id, UPGRADE_STATUS_SLOT));
    // `creationTimestamp` is the lowest packed field of `UpgradeStatus`.
    vm.store(PROTOCOL_UPGRADE_HANDLER, statusSlot, bytes32(block.timestamp));
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));

    vm.warp(block.timestamp + LEGAL_VETO_PERIOD);
    vm.prank(handler.securityCouncil());
    handler.approveUpgradeSecurityCouncil(id);

    vm.warp(block.timestamp + UPGRADE_DELAY_PERIOD);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Ready));
  }

  function _redeploySecurityCouncil() internal returns (MainnetRedeploySecurityCouncil _redeploy) {
    vm.setEnv("PRIVATE_KEY", vm.toString(vm.createWallet("security council deployer").privateKey));
    _redeploy = new MainnetRedeploySecurityCouncil();
    _redeploy.run();
  }

  function test_MainnetForkRevertWhen_SecurityCouncilRedeployedWithAnotherZkFoundation() external onlyMainnet {
    vm.prank(PROTOCOL_UPGRADE_HANDLER);
    handler.updateZkFoundation(makeAddr("another ZK Foundation"));

    MainnetRedeploySecurityCouncil redeploy = new MainnetRedeploySecurityCouncil();
    vm.expectRevert("Handler and board disagree on the ZK Foundation");
    redeploy.run();
  }

  function test_MainnetForkSecurityCouncilRedeployed() external onlyMainnet {
    MainnetRedeploySecurityCouncil redeploy = _redeploySecurityCouncil();
    SCRedeployedContracts memory redeployed = redeploy.getDeployedAddresses();

    // The retained members are exactly the members of the current Security Council.
    SecurityCouncil newSecurityCouncil = SecurityCouncil(redeployed.securityCouncil);
    assertEq(address(newSecurityCouncil.PROTOCOL_UPGRADE_HANDLER()), PROTOCOL_UPGRADE_HANDLER);
    for (uint256 i = 0; i < 8; i++) {
      assertEq(newSecurityCouncil.members(i), SecurityCouncil(securityCouncil).members(i));
    }
    EmergencyUpgradeBoard newBoard = EmergencyUpgradeBoard(redeployed.emergencyUpgradeBoard);
    assertEq(address(newBoard.PROTOCOL_UPGRADE_HANDLER()), PROTOCOL_UPGRADE_HANDLER);
    assertEq(newBoard.SECURITY_COUNCIL(), redeployed.securityCouncil);
    assertEq(newBoard.ZK_FOUNDATION_SAFE(), zkFoundationSafe);

    // The generated calls rotate both through the regular upgrade flow.
    IProtocolUpgradeHandler.UpgradeProposal memory rotation = IProtocolUpgradeHandler.UpgradeProposal({
      calls: redeploy.getGeneratedCalls(), salt: bytes32(0), executor: address(0)
    });
    _passUpgrade(rotation);
    handler.execute(rotation);
    assertEq(handler.securityCouncil(), redeployed.securityCouncil);
    assertEq(handler.emergencyUpgradeBoard(), redeployed.emergencyUpgradeBoard);
    assertEq(handler.zkFoundation(), zkFoundationSafe);
  }
}
