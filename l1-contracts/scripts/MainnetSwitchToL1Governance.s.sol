// SPDX-License-Identifier: MIT

pragma solidity 0.8.24;

import "forge-std/Script.sol";
import {console2} from "forge-std/Test.sol";

import {SwitchToL1Governance} from "./SwitchToL1Governance.s.sol";

/// @title MainnetSwitchToL1Governance
/// @notice Moves the start of protocol upgrades on mainnet from the L2 protocol governance to the L1 Protocol Governor:
/// deploys the new ProtocolUpgradeHandler implementation and generates the protocol upgrade Call[] that installs it.
/// See SwitchToL1Governance for details.
///
/// Everything except the handler address and the L1 Protocol Governor is read from the handler.
///
/// Usage:
///   L1_PROTOCOL_GOVERNOR=<L1 Protocol Timelock> [CREATE2_SALT=<bytes32>] [DEPLOY_OUTPUT_TOML=<path>] \
///     forge script scripts/MainnetSwitchToL1Governance.s.sol:MainnetSwitchToL1Governance \
///     --rpc-url <L1_MAINNET_RPC> --broadcast --verify --etherscan-api-key <KEY> \
///     <--private-key|--ledger|--account> ... -vvvv
contract MainnetSwitchToL1Governance is SwitchToL1Governance {
    // ProtocolUpgradeHandler proxy on mainnet
    // (verified via Bridgehub.owner() at 0x303a465B659cBB0ab36eE643eA362c509EEb5213)
    address constant PROTOCOL_UPGRADE_HANDLER = 0xE30Dca3047B37dc7d88849dE4A4Dc07937ad5Ab3;

    function run() external {
        console2.log("=== Mainnet switch to the L1 protocol governance ===");

        runSwitchToL1Governance(PROTOCOL_UPGRADE_HANDLER, false);
    }
}
