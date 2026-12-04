// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import "forge-std/Script.sol";
import {console2} from "forge-std/Test.sol";

import {SwitchToL1Governance} from "./SwitchToL1Governance.s.sol";

/// @title StageSwitchToL1Governance
/// @notice Moves the start of protocol upgrades on the stage environment from the L2 protocol governance to the L1
/// Protocol Governor. See MainnetSwitchToL1Governance for details.
///
/// Usage:
///   L1_PROTOCOL_GOVERNOR=<L1 Protocol Timelock> [CREATE2_SALT=<bytes32>] [DEPLOY_OUTPUT_TOML=<path>] \
///     forge script scripts/StageSwitchToL1Governance.s.sol:StageSwitchToL1Governance \
///     --rpc-url <L1_STAGE_RPC> --broadcast --verify --etherscan-api-key <KEY> \
///     <--private-key|--ledger|--account> ... -vvvv
contract StageSwitchToL1Governance is SwitchToL1Governance {
    // ProtocolUpgradeHandler on stage (testnet)
    // (verified via stage Bridgehub.owner() at 0x236D1c3Ff32Bd0Ca26b72Af287E895627c0478cE)
    address constant PROTOCOL_UPGRADE_HANDLER = 0x8f08627524aeD610192132A425D6b9C32a1727EF;

    function run() external {
        console2.log("=== Stage switch to the L1 protocol governance ===");

        // Stage runs the TestnetProtocolUpgradeHandler.
        runSwitchToL1Governance(PROTOCOL_UPGRADE_HANDLER, true);
    }
}
