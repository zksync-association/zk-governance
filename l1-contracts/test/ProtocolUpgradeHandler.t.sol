// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import {Test, stdStorage, StdStorage} from "forge-std/Test.sol";

import {Callee} from "./utils/Callee.t.sol";
import {EmptyContract} from "./utils/EmptyContract.t.sol";
import {StateTransitionManagerMock} from "./mocks/StateTransitionManagerMock.t.sol";
import {BridgehubMock} from "./mocks/BridgehubMock.t.sol";
import {IProtocolUpgradeHandler} from "../src/interfaces/IProtocolUpgradeHandler.sol";
import {IStateTransitionManager} from "../src/interfaces/IStateTransitionManager.sol";
import {IPausable} from "../src/interfaces/IPausable.sol";

import {ProtocolUpgradeHandler} from "../src/ProtocolUpgradeHandler.sol";
import {MockChainAssetHandler} from "./mocks/MockChainAssetHandler.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IChainTypeManager} from "../src/interfaces/IChainTypeManager.sol";
import {IBridgeHub} from "../src/interfaces/IBridgeHub.sol";

contract TestProtocolUpgradeHandler is Test {
  using stdStorage for StdStorage;

  /// @dev EIP-1967 admin slot: `bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)`.
  bytes32 constant PROXY_ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

  address securityCouncil;
  address zkFoundation;
  address emergencyUpgradeBoard;
  address l1ProtocolGovernor;
  IChainTypeManager chainTypeManager;
  IChainTypeManager zksyncOSChainTypeManager;
  IBridgeHub bridgeHub;
  IPausable l1Nullifier;
  IPausable l1AssetRouter;
  IPausable l1NativeTokenVault;

  ProtocolUpgradeHandler handler;
  MockChainAssetHandler chainAssetHandler;
  uint256[] chainIds;

  function _resetUpgradeCycle() internal {
    stdstore.target(address(handler)).sig("protocolFrozenUntil()").checked_write(uint256(0));
    stdstore.target(address(handler)).sig("lastFreezeStatusInUpgradeCycle()").checked_write(uint256(0));
  }

  function _expectFreezeAttempt() internal {
    for (uint256 i = 0; i < chainIds.length; i++) {
      address expectedChainTypeManager = bridgeHub.chainTypeManager(chainIds[i]);
      vm.expectCall(
        expectedChainTypeManager, abi.encodeWithSelector(IChainTypeManager.freezeChain.selector, (chainIds[i]))
      );
    }
    vm.expectCall(address(bridgeHub), abi.encodeWithSelector(IPausable.pause.selector));
    vm.expectCall(address(l1AssetRouter), abi.encodeWithSelector(IPausable.pause.selector));
  }

  function _expectUnfreezeAttempt() internal {
    for (uint256 i = 0; i < chainIds.length; i++) {
      address expectedChainTypeManager = bridgeHub.chainTypeManager(chainIds[i]);
      vm.expectCall(
        expectedChainTypeManager, abi.encodeWithSelector(IChainTypeManager.unfreezeChain.selector, (chainIds[i]))
      );
    }
  }

  function _emptyProposal(bytes32 _salt) internal returns (IProtocolUpgradeHandler.UpgradeProposal memory) {
    return IProtocolUpgradeHandler.UpgradeProposal({
      calls: new IProtocolUpgradeHandler.Call[](0), executor: address(0), salt: _salt
    });
  }

  function _startUpgrade(IProtocolUpgradeHandler.UpgradeProposal memory proposal) internal returns (bytes32 id) {
    id = keccak256(abi.encode(proposal));
    vm.prank(l1ProtocolGovernor);
    handler.startUpgrade(proposal);
  }

  function _approveBySecurityCouncil(bytes32 _id) internal {
    vm.prank(securityCouncil);
    handler.approveUpgradeSecurityCouncil(_id);
  }

  function _approveByZkFoundation(bytes32 _id) internal {
    vm.prank(zkFoundation);
    handler.approveUpgradeZkFoundation(_id);
  }

  function _passLegalVeto(bool _extendedLegalPeriod, bytes32 _id) internal {
    if (_extendedLegalPeriod) {
      (uint48 creationTimestamp,,,,) = handler.upgradeStatus(_id);
      vm.warp(creationTimestamp + 3 days - 1);
      vm.prank(zkFoundation);
      handler.extendLegalVeto(_id);
      vm.warp(creationTimestamp + 7 days);
    } else {
      (uint48 creationTimestamp,,,,) = handler.upgradeStatus(_id);
      vm.warp(creationTimestamp + 3 days);
    }
  }

  function _makeUpgradeReady(
    bool _extendedLegalPeriod,
    bool _approvedByZkFoundation,
    bool _approvedBySecurityCouncil,
    bytes32 _id,
    uint256 _delayAfterApprove
  ) internal {
    _passLegalVeto(_extendedLegalPeriod, _id);
    vm.assume(_approvedByZkFoundation || _approvedBySecurityCouncil);
    if (_approvedByZkFoundation) {
      _approveByZkFoundation(_id);
    }

    if (_approvedBySecurityCouncil) {
      _approveBySecurityCouncil(_id);
    } else {
      vm.warp(block.timestamp + 30 days);
    }
    uint256 delayAfterApprove = bound(_delayAfterApprove, 1, type(uint256).max - block.timestamp - 1 days);
    vm.warp(block.timestamp + 1 days + delayAfterApprove);
  }

  constructor() {
    chainIds.push(1);
    chainIds.push(300);
    chainIds.push(324);
    securityCouncil = makeAddr("securityCouncil");
    zkFoundation = makeAddr("zkFoundation");
    emergencyUpgradeBoard = makeAddr("emergencyUpgradeBoard");
    l1ProtocolGovernor = makeAddr("l1ProtocolGovernor");

    uint256[] memory eraChainIds = new uint256[](2);
    eraChainIds[0] = chainIds[1];
    eraChainIds[1] = chainIds[2];

    uint256[] memory zksyncOSChainIds = new uint256[](1);
    zksyncOSChainIds[0] = chainIds[0];

    chainTypeManager = IChainTypeManager(address(new StateTransitionManagerMock(eraChainIds)));
    zksyncOSChainTypeManager = IChainTypeManager(address(new StateTransitionManagerMock(zksyncOSChainIds)));

    BridgehubMock bridgeHubMock = new BridgehubMock(chainIds);
    bridgeHubMock.setChainTypeManager(chainIds[0], address(zksyncOSChainTypeManager));
    bridgeHubMock.setChainTypeManager(chainIds[1], address(chainTypeManager));
    bridgeHubMock.setChainTypeManager(chainIds[2], address(chainTypeManager));
    bridgeHub = IBridgeHub(address(bridgeHubMock));
    l1Nullifier = IPausable(address(new EmptyContract()));
    l1AssetRouter = IPausable(address(new EmptyContract()));
    l1NativeTokenVault = IPausable(address(new EmptyContract()));
    chainAssetHandler = new MockChainAssetHandler();

    handler = _deployProtocolUpgradeHanlder(
      securityCouncil,
      zkFoundation,
      emergencyUpgradeBoard,
      l1ProtocolGovernor,
      chainTypeManager,
      zksyncOSChainTypeManager,
      bridgeHub,
      l1Nullifier,
      l1AssetRouter,
      l1NativeTokenVault
    );
  }

  function _deployProtocolUpgradeHanlder(
    address securityCouncil,
    address zkFoundation,
    address emergencyUpgradeBoard,
    address l1ProtocolGovernor,
    IChainTypeManager chainTypeManager,
    IChainTypeManager zksyncOSChainTypeManager,
    IBridgeHub bridgeHub,
    IPausable l1Nullifier,
    IPausable l1AssetRouter,
    IPausable l1NativeTokenVault
  ) internal returns (ProtocolUpgradeHandler handler) {
    ProtocolUpgradeHandler impl = new ProtocolUpgradeHandler(
      l1ProtocolGovernor,
      chainTypeManager,
      zksyncOSChainTypeManager,
      bridgeHub,
      l1Nullifier,
      l1AssetRouter,
      l1NativeTokenVault,
      chainAssetHandler
    );

    TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
      address(impl),
      makeAddr("handlerOwner"),
      abi.encodeCall(ProtocolUpgradeHandler.initialize, (securityCouncil, zkFoundation, emergencyUpgradeBoard))
    );

    handler = ProtocolUpgradeHandler(payable(proxy));
  }

  function test_constructorEvents() public {
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.ChangeSecurityCouncil(address(0), securityCouncil);
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.ChangeZkFoundation(address(0), zkFoundation);
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.ChangeEmergencyUpgradeBoard(address(0), emergencyUpgradeBoard);

    ProtocolUpgradeHandler testHandler = _deployProtocolUpgradeHanlder(
      securityCouncil,
      zkFoundation,
      emergencyUpgradeBoard,
      l1ProtocolGovernor,
      chainTypeManager,
      zksyncOSChainTypeManager,
      bridgeHub,
      l1Nullifier,
      l1AssetRouter,
      l1NativeTokenVault
    );
    assertEq(testHandler.securityCouncil(), securityCouncil);
    assertEq(testHandler.zkFoundation(), zkFoundation);
    assertEq(testHandler.emergencyUpgradeBoard(), emergencyUpgradeBoard);
    assertEq(testHandler.L1_PROTOCOL_GOVERNOR(), l1ProtocolGovernor);
    assertEq(address(testHandler.ERA_CHAIN_TYPE_MANAGER()), address(chainTypeManager));
    assertEq(address(testHandler.CHAIN_TYPE_MANAGER()), address(chainTypeManager));
    assertEq(address(testHandler.ZKSYNC_OS_CHAIN_TYPE_MANAGER()), address(zksyncOSChainTypeManager));
    assertEq(address(testHandler.BRIDGE_HUB()), address(bridgeHub));
    assertEq(address(testHandler.L1_NULLIFIER()), address(l1Nullifier));
    assertEq(address(testHandler.L1_ASSET_ROUTER()), address(l1AssetRouter));
    assertEq(address(testHandler.L1_NATIVE_TOKEN_VAULT()), address(l1NativeTokenVault));
    assertEq(address(testHandler.CHAIN_ASSET_HANDLER()), address(chainAssetHandler));
  }

  function test_RevertWhen_ZeroL1ProtocolGovernor() public {
    vm.expectRevert("L1 Protocol Governor can't be zero address");
    new ProtocolUpgradeHandler(
      address(0),
      chainTypeManager,
      zksyncOSChainTypeManager,
      bridgeHub,
      l1Nullifier,
      l1AssetRouter,
      l1NativeTokenVault,
      chainAssetHandler
    );
  }

  function testFuzz_RevertWhen_StartUpgradeNotL1ProtocolGovernor(address _caller) public {
    // The proxy admin can't call the implementation at all, so it is excluded.
    address proxyAdmin = address(uint160(uint256(vm.load(address(handler), PROXY_ADMIN_SLOT))));
    vm.assume(_caller != l1ProtocolGovernor && _caller != proxyAdmin);
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("1"));
    vm.expectRevert("Only L1 Protocol Governor is allowed to call this function");
    vm.prank(_caller);
    handler.startUpgrade(proposal);
  }

  function test_RevertWhen_StartUpgradeWithL2MessageProof() public {
    // The L2 -> L1 message entrypoint was removed: the old selector hits no function and the proxy has no fallback.
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("1"));
    bytes memory legacyCall = abi.encodeWithSignature(
      "startUpgrade(uint256,uint256,uint16,bytes32[],((address,uint256,bytes)[],address,bytes32))",
      uint256(100),
      uint256(0),
      uint16(10),
      new bytes32[](11),
      proposal
    );
    vm.prank(l1ProtocolGovernor);
    (bool success,) = address(handler).call(legacyCall);
    assertFalse(success);
    assertEq(
      uint8(handler.upgradeState(keccak256(abi.encode(proposal)))), uint8(IProtocolUpgradeHandler.UpgradeState.None)
    );
  }

  function test_RevertWhen_StartUpgradeExecutorIsEmergencyUpgradeBoard() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("1"));
    proposal.executor = emergencyUpgradeBoard;
    vm.expectRevert("Emergency Upgrade Board can't execute usual upgrade");
    vm.prank(l1ProtocolGovernor);
    handler.startUpgrade(proposal);
  }

  function test_StartUpgradeCantReuseProposal() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("2"));

    vm.prank(l1ProtocolGovernor);
    handler.startUpgrade(proposal);

    vm.expectRevert("Upgrade with this id already exists");
    vm.prank(l1ProtocolGovernor);
    handler.startUpgrade(proposal);
  }

  function test_StartUpgrade() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("3"));
    bytes32 id = keccak256(abi.encode(proposal));
    IProtocolUpgradeHandler.UpgradeStatus memory expectedStatus = IProtocolUpgradeHandler.UpgradeStatus({
      creationTimestamp: uint48(block.timestamp),
      securityCouncilApprovalTimestamp: 0,
      zkFoundationApproval: false,
      zkFoundationExtendedLegalVeto: false,
      executed: false
    });

    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.UpgradeStarted(id, proposal);
    vm.prank(l1ProtocolGovernor);
    handler.startUpgrade(proposal);

    (
      uint48 creationTimestamp,
      uint48 securityCouncilApprovalTimestamp,
      bool zkFoundationApproval,
      bool zkFoundationExtendedLegalVeto,
      bool executed
    ) = handler.upgradeStatus(id);
    assertEq(creationTimestamp, expectedStatus.creationTimestamp);
    assertEq(securityCouncilApprovalTimestamp, expectedStatus.securityCouncilApprovalTimestamp);
    assertEq(zkFoundationApproval, expectedStatus.zkFoundationApproval);
    assertEq(zkFoundationExtendedLegalVeto, expectedStatus.zkFoundationExtendedLegalVeto);
    assertEq(executed, expectedStatus.executed);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));
  }

  function test_RevertWhen_ApproveSecurityCouncilInLegalVeto() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("4"));
    bytes32 id = keccak256(abi.encode(proposal));
    vm.expectRevert("Upgrade with this id is not waiting for the approval from Security Council");
    vm.prank(securityCouncil);
    handler.approveUpgradeSecurityCouncil(id);
  }

  function test_RevertWhen_ApproveZkFoundationInLegalVeto() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal(bytes32("5"));
    bytes32 id = keccak256(abi.encode(proposal));
    vm.expectRevert("Upgrade with this id is not waiting for the approval from ZK Foundation");
    vm.prank(zkFoundation);
    handler.approveUpgradeZkFoundation(id);
  }

  function test_RevertWhen_ApproveUpgradeSecurityCouncilOnlySecurityCouncil() public {
    vm.expectRevert("Only Security Council is allowed to call this function");
    handler.approveUpgradeSecurityCouncil(bytes32(uint256(0x01)));
  }

  function test_RevertWhen_SoftFreezeOnlySecurityCouncil() public {
    vm.expectRevert("Only Security Council is allowed to call this function");
    handler.softFreeze();
  }

  function test_RevertWhen_HardFreezeOnlySecurityCouncil() public {
    vm.expectRevert("Only Security Council is allowed to call this function");
    handler.hardFreeze();
  }

  function test_RevertWhen_ExtendLegalVetoOnlyZkFoundation() public {
    vm.expectRevert("Only ZK Foundation is allowed to call this function");
    handler.extendLegalVeto(bytes32(uint256(0x01)));
  }

  function test_RevertWhen_ApproveUpgradeZkFoundationOnlyZkFoundation() public {
    vm.expectRevert("Only ZK Foundation is allowed to call this function");
    handler.approveUpgradeZkFoundation(bytes32(uint256(0x01)));
  }

  function test_RevertWhen_ExtendLegalVetoAlreadyExtended() public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("already extended")));

    vm.startPrank(zkFoundation);
    handler.extendLegalVeto(id);
    vm.expectRevert("Legal veto period is already extended");
    handler.extendLegalVeto(id);
    vm.stopPrank();
  }

  function test_RevertWhen_ApproveUpgradeZkFoundationAlreadyApproved() public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("already approved")));
    _passLegalVeto(false, id);

    vm.startPrank(zkFoundation);
    handler.approveUpgradeZkFoundation(id);
    vm.expectRevert("Upgrade is already approved by ZK Foundation");
    handler.approveUpgradeZkFoundation(id);
    vm.stopPrank();
  }

  function test_RevertWhen_ApproveUpgradeSecurityCouncilNotStarted() public {
    vm.prank(securityCouncil);
    vm.expectRevert("Upgrade with this id is not waiting for the approval from Security Council");
    handler.approveUpgradeSecurityCouncil(bytes32(uint256(0x01)));
  }

  function test_LegalVetoNotEndAfterThreeDaysMinusOneSecond() public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("6")));
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));

    vm.warp(block.timestamp + 3 days - 1);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));
  }

  function test_ExtendedLegalVetoNotEndAfterSevenDaysMinusOneSecond() public {
    uint256 startTimestamp = block.timestamp;
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("8")));
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));

    vm.warp(startTimestamp + 3 days - 1);
    vm.prank(zkFoundation);
    handler.extendLegalVeto(id);
    vm.warp(startTimestamp + 7 days - 1);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));
  }

  function test_CheckStatusAfterLegalVetoEnd(bool _extendedLegalPeriod) public {
    uint256 startTimestamp = block.timestamp;
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("9")));
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.LegalVetoPeriod));

    _passLegalVeto(_extendedLegalPeriod, id);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Waiting));
  }

  function test_ApproveUpgradeSecurityCouncilAfterPassingLegalVeto(bool _extendedLegalPeriod) public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("10")));

    _passLegalVeto(_extendedLegalPeriod, id);
    vm.prank(securityCouncil);
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.UpgradeApprovedBySecurityCouncil(id);
    handler.approveUpgradeSecurityCouncil(id);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.ExecutionPending));
  }

  function testApproveUpgradeSecurityCouncilAfterLegalVetoReadyStatusAfterOneDay(bool _extendedLegalPeriod) public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("12")));

    _passLegalVeto(_extendedLegalPeriod, id);
    vm.prank(securityCouncil);
    handler.approveUpgradeSecurityCouncil(id);
    vm.warp(block.timestamp + 1 days);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Ready));
  }

  function testApproveUpgradeSecurityCouncilAfterLegalVetoExecutionPendingStatusAfterOneDayMinusOne(bool _extendedLegalPeriod)
    public
  {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("14")));

    _passLegalVeto(_extendedLegalPeriod, id);
    vm.prank(securityCouncil);
    handler.approveUpgradeSecurityCouncil(id);
    vm.warp(block.timestamp + 1 days - 1);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.ExecutionPending));
  }

  function testApproveUpgradeZkFoundationNotWaiting(bool _extendedOrNotLegalVeto) public {
    bytes32 id = _startUpgrade(_emptyProposal(bytes32("16")));
    _passLegalVeto(_extendedOrNotLegalVeto, id);
    _approveBySecurityCouncil(id);

    vm.prank(zkFoundation);
    vm.expectRevert("Upgrade with this id is not waiting for the approval from ZK Foundation");
    handler.approveUpgradeZkFoundation(bytes32(uint256(0x01)));
  }

  function testApprovalFromZkFoundation(bool _extendedOrNotLegalVeto) public {
    bytes32 id = _startUpgrade(_emptyProposal("20"));
    _passLegalVeto(_extendedOrNotLegalVeto, id);

    IProtocolUpgradeHandler.UpgradeStatus memory expectedStatus = IProtocolUpgradeHandler.UpgradeStatus({
      creationTimestamp: uint48(block.timestamp),
      securityCouncilApprovalTimestamp: 0,
      zkFoundationApproval: true,
      zkFoundationExtendedLegalVeto: false,
      executed: false
    });

    vm.prank(zkFoundation);
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.UpgradeApprovedByZkFoundation(id);
    handler.approveUpgradeZkFoundation(id);
  }

  function testUpgradeExpiration(bool _extendedOrNotLegalVeto) public {
    bytes32 id = _startUpgrade(_emptyProposal("20"));
    _passLegalVeto(_extendedOrNotLegalVeto, id);

    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Waiting));

    vm.warp(block.timestamp + 30 days);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Expired));
  }

  function testUpgradeReadyUnderZkFoundationApproval(bool _extendedOrNotLegalVeto) public {
    bytes32 id = _startUpgrade(_emptyProposal("21"));
    _passLegalVeto(_extendedOrNotLegalVeto, id);

    _approveByZkFoundation(id);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Waiting));

    vm.warp(block.timestamp + 30 days);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.ExecutionPending));

    vm.warp(block.timestamp + 1 days);
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Ready));
  }

  function testExecuteUpgradeOnlyReady(bool _extendedOrNotLegalVeto) public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal("22");
    bytes32 id = _startUpgrade(proposal);
    _passLegalVeto(_extendedOrNotLegalVeto, id);

    _approveByZkFoundation(id);

    vm.expectRevert("Upgrade is not yet ready");
    handler.execute(proposal);

    _approveBySecurityCouncil(id);
    vm.expectRevert("Upgrade is not yet ready");
    handler.execute(proposal);

    // Now, it should work fine.

    vm.warp(block.timestamp + 1 days);

    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.UpgradeExecuted(id);
    handler.execute(proposal);
  }

  function testExecuteMsgSenderAuthorized(
    bool _extendedLegalPeriod,
    bool _approvedByZkFoundation,
    bool _approvedBySecurityCouncil,
    uint256 _delayAfterApprove
  ) public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal("23");
    proposal.executor = makeAddr("executor");
    bytes32 id = _startUpgrade(proposal);
    _makeUpgradeReady(_extendedLegalPeriod, _approvedByZkFoundation, _approvedBySecurityCouncil, id, _delayAfterApprove);

    vm.expectRevert("msg.sender is not authorized to perform the upgrade");
    handler.execute(proposal);

    vm.prank(proposal.executor);
    handler.execute(proposal);
  }

  function testExecuteReentrancy(
    bool _extendedLegalPeriod,
    bool _approvedByZkFoundation,
    bool _approvedBySecurityCouncil,
    uint256 _delayAfterApprove
  ) public {
    Callee callee = new Callee();
    IProtocolUpgradeHandler.Call memory call = IProtocolUpgradeHandler.Call({
      target: address(callee), value: 0, data: abi.encodeWithSelector(Callee.reenterCaller.selector)
    });
    IProtocolUpgradeHandler.Call[] memory calls = new IProtocolUpgradeHandler.Call[](1);
    calls[0] = call;
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = IProtocolUpgradeHandler.UpgradeProposal({
      calls: calls,
      // Anyone can execute
      executor: address(0x0),
      salt: bytes32(0)
    });
    callee.setCalldataForReentrancy(abi.encodeWithSelector(IProtocolUpgradeHandler.execute.selector, proposal));

    bytes32 id = _startUpgrade(proposal);
    _makeUpgradeReady(_extendedLegalPeriod, _approvedByZkFoundation, _approvedBySecurityCouncil, id, _delayAfterApprove);
    vm.expectRevert("Upgrade is not yet ready");
    handler.execute(proposal);
  }

  function testExecuteCorrectData(
    bool _extendedLegalPeriod,
    bool _approvedByZkFoundation,
    bool _approvedBySecurityCouncil,
    uint256 _delayAfterApprove
  ) public {
    Callee callee = new Callee();

    uint256[] memory values = new uint256[](3);
    values[0] = 0;
    values[1] = 100;
    values[2] = 150;

    bytes[] memory calldatas = new bytes[](3);
    calldatas[0] = hex"";
    calldatas[1] = hex"abacaba1";
    calldatas[2] = hex"bababab1";

    IProtocolUpgradeHandler.Call[] memory calls = new IProtocolUpgradeHandler.Call[](3);

    for (uint256 i = 0; i < 3; i++) {
      calls[i] = IProtocolUpgradeHandler.Call({target: address(callee), value: values[i], data: calldatas[i]});
    }

    IProtocolUpgradeHandler.UpgradeProposal memory proposal = IProtocolUpgradeHandler.UpgradeProposal({
      calls: calls,
      // Anyone can execute
      executor: address(0x0),
      salt: bytes32(0)
    });
    bytes32 id = _startUpgrade(proposal);
    _makeUpgradeReady(_extendedLegalPeriod, _approvedByZkFoundation, _approvedBySecurityCouncil, id, _delayAfterApprove);

    vm.deal(address(handler), 1 ether);
    handler.execute(proposal);

    uint256[] memory recordedValues = callee.getRecordedValues();
    bytes[] memory recordedCalldatas = callee.getRecordedCalldatas();

    assertEq(recordedValues, values);
    // Foundry does not allowed comparing bytes[] out of the box, so we do this instead
    assertEq(keccak256(abi.encode(calldatas)), keccak256(abi.encode(recordedCalldatas)));
  }

  function testRevertWhen_UpdateSecurityCouncilOnlySelf() public {
    vm.expectRevert("Only upgrade handler contract itself is allowed to call this function");
    handler.updateSecurityCouncil(securityCouncil);
  }

  function test_RevertWhen_UpdateZkFoundationOnlySelf() public {
    vm.expectRevert("Only upgrade handler contract itself is allowed to call this function");
    handler.updateZkFoundation(zkFoundation);
  }

  function test_RevertWhen_UpdateEmergencyProtocolBoardOnlySelf() public {
    vm.expectRevert("Only upgrade handler contract itself is allowed to call this function");
    handler.updateEmergencyUpgradeBoard(emergencyUpgradeBoard);
  }

  function testUpdateGuadiansAndSecurityCouncil(
    bool _extendedLegalPeriod,
    bool _approvedByZkFoundation,
    bool _approvedBySecurityCouncil,
    uint256 _delayAfterApprove
  ) public {
    address newSecurityCouncil = address(0x1000);
    address newZkFoundation = address(0x1001);

    // Just in case so that the test makes sense
    assertNotEq(newSecurityCouncil, securityCouncil);
    assertNotEq(newZkFoundation, zkFoundation);

    IProtocolUpgradeHandler.Call[] memory calls = new IProtocolUpgradeHandler.Call[](2);
    calls[0] = IProtocolUpgradeHandler.Call({
      target: address(handler),
      value: 0,
      data: abi.encodeWithSelector(ProtocolUpgradeHandler.updateSecurityCouncil.selector, newSecurityCouncil)
    });
    calls[1] = IProtocolUpgradeHandler.Call({
      target: address(handler),
      value: 0,
      data: abi.encodeWithSelector(ProtocolUpgradeHandler.updateZkFoundation.selector, newZkFoundation)
    });

    IProtocolUpgradeHandler.UpgradeProposal memory proposal = IProtocolUpgradeHandler.UpgradeProposal({
      calls: calls,
      // Anyone can execute
      executor: address(0x0),
      salt: bytes32(0)
    });

    bytes32 id = _startUpgrade(proposal);
    _makeUpgradeReady(_extendedLegalPeriod, _approvedByZkFoundation, _approvedBySecurityCouncil, id, _delayAfterApprove);
    handler.execute(proposal);

    assertEq(handler.securityCouncil(), newSecurityCouncil);
    assertEq(handler.zkFoundation(), newZkFoundation);
  }

  function test_softFreeze() public {
    _resetUpgradeCycle();
    uint256 protocolFrozenUntil = block.timestamp + 12 hours;
    vm.expectEmit(true, false, false, true);
    emit IProtocolUpgradeHandler.SoftFreeze(protocolFrozenUntil);
    _expectFreezeAttempt();

    vm.prank(securityCouncil);
    handler.softFreeze();

    assertEq(uint256(handler.lastFreezeStatusInUpgradeCycle()), uint256(IProtocolUpgradeHandler.FreezeStatus.Soft));
    assertEq(protocolFrozenUntil, handler.protocolFrozenUntil());
  }

  function test_RevertWhen_ReinforceFreezeWithoutFreeze() public {
    _resetUpgradeCycle();
    vm.expectRevert("Protocol should be already frozen");
    handler.reinforceFreeze();
  }

  function test_RevertWhen_ReinforceFreezeOneChainWithoutFreeze(uint256 _chainId) public {
    _resetUpgradeCycle();
    vm.expectRevert("Protocol should be already frozen");
    handler.reinforceFreezeOneChain(_chainId);
  }

  function test_softFreezeReinforceFreeze(uint256 _timeAfterFreeze) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.softFreeze();

    uint256 timeAfterFreeze = bound(_timeAfterFreeze, block.timestamp, block.timestamp + 12 hours);
    vm.warp(timeAfterFreeze);
    _expectFreezeAttempt();
    handler.reinforceFreeze();
  }

  function test_softFreezeReinforceFreezeOneChain(uint256 _timeAfterFreeze, uint8 _chainIdPos) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.softFreeze();

    uint256 timeAfterFreeze = bound(_timeAfterFreeze, block.timestamp, block.timestamp + 12 hours);
    vm.warp(timeAfterFreeze);
    uint256 chainIdPos = bound(_chainIdPos, 0, chainIds.length - 1);
    uint256 chainId = chainIds[chainIdPos];
    address expectedChainTypeManager = bridgeHub.chainTypeManager(chainId);
    vm.expectCall(expectedChainTypeManager, abi.encodeWithSelector(IChainTypeManager.freezeChain.selector, chainId));
    handler.reinforceFreezeOneChain(chainId);
  }

  function test_RevertWhen_softFreezeReinforceFreezeOneChainChainIdIsNotRegistered(
    uint256 _timeAfterFreeze,
    uint256 _chainId
  ) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.softFreeze();

    uint256 timeAfterFreeze = bound(_timeAfterFreeze, block.timestamp, block.timestamp + 12 hours);
    for (uint256 i = 0; i < chainIds.length; i++) {
      vm.assume(chainIds[i] != _chainId);
    }
    vm.warp(timeAfterFreeze);
    vm.expectRevert();
    handler.reinforceFreezeOneChain(_chainId);
  }

  function test_unfreezeAfterSoftFreezeSecurityCouncil(uint256 _ufreezeAfter) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.softFreeze();
    _ufreezeAfter = bound(_ufreezeAfter, block.timestamp, type(uint256).max);
    vm.warp(_ufreezeAfter);
    _expectUnfreezeAttempt();
    vm.prank(securityCouncil);
    handler.unfreeze();
    assertEq(
      uint256(handler.lastFreezeStatusInUpgradeCycle()), uint256(IProtocolUpgradeHandler.FreezeStatus.AfterSoftFreeze)
    );
    assertEq(0, handler.protocolFrozenUntil());
  }

  function test_unfreezeAfterHardFreezeSecurityCouncil(uint256 _ufreezeAfter) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.hardFreeze();
    _ufreezeAfter = bound(_ufreezeAfter, block.timestamp, type(uint256).max);
    vm.warp(_ufreezeAfter);
    _expectUnfreezeAttempt();
    vm.prank(securityCouncil);
    handler.unfreeze();
    assertEq(
      uint256(handler.lastFreezeStatusInUpgradeCycle()), uint256(IProtocolUpgradeHandler.FreezeStatus.AfterHardFreeze)
    );
    assertEq(0, handler.protocolFrozenUntil());
  }

  function test_reinforceUnfreezeOneChainUsesMappedChainTypeManager(uint8 _chainIdPos) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.softFreeze();

    vm.prank(securityCouncil);
    handler.unfreeze();

    uint256 chainIdPos = bound(_chainIdPos, 0, chainIds.length - 1);
    uint256 chainId = chainIds[chainIdPos];
    address expectedChainTypeManager = bridgeHub.chainTypeManager(chainId);
    vm.expectCall(expectedChainTypeManager, abi.encodeWithSelector(IChainTypeManager.unfreezeChain.selector, chainId));
    handler.reinforceUnfreezeOneChain(chainId);
  }

  function test_RevertWhen_hardFreezeAfterHardFreezeSecurityCouncil(uint256 _hardFreezeAfter) public {
    _resetUpgradeCycle();
    vm.prank(securityCouncil);
    handler.hardFreeze();
    _hardFreezeAfter = bound(_hardFreezeAfter, block.timestamp, type(uint256).max);
    vm.warp(_hardFreezeAfter);
    vm.expectRevert("Protocol can't be hard frozen");
    vm.prank(securityCouncil);
    handler.hardFreeze();
  }

  function test_Receive() public {
    address randomAddress = address(0x1000);
    vm.deal(address(randomAddress), 1 ether);
    vm.prank(randomAddress);
    payable(handler).send(1 ether);
  }

  function test_revertWhen_ExecuteSameEmergencyProposalMultipleTimes() public {
    IProtocolUpgradeHandler.UpgradeProposal memory proposal = _emptyProposal("22");
    proposal.executor = emergencyUpgradeBoard;
    bytes32 id = keccak256(abi.encode(proposal));
    vm.startPrank(proposal.executor);
    // once
    handler.executeEmergencyUpgrade(proposal);
    // state is done
    assertEq(uint8(handler.upgradeState(id)), uint8(IProtocolUpgradeHandler.UpgradeState.Done));
    vm.expectRevert("Upgrade already exists");
    // Try second time
    handler.executeEmergencyUpgrade(proposal);
  }
}
