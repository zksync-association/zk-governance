## Env vars required for re-deployment

The below are the values required to re-deploy the **current** version given a deployment of the **previous** version [b1d1bdce1def3c036c06e449787a3763bf47e766](https://github.com/zksync-association/zk-governance/tree/b1d1bdce1def3c036c06e449787a3763bf47e766)).
The Security Council members are copied from the current Security Council, which must have exactly 8 members (`SecurityCouncil` requires 8).

`MainnetRedeploy.s.sol`
```bash
PRIVATE_KEY= # Deployer
CREATE3_FACTORY=0x9fBB3DF7C40Da2e5A0dE984fFE2CCB7C47cd0ABf
L1_PROTOCOL_GOVERNOR= # L1 Protocol Timelock
ZKSYNC_OS_CHAIN_TYPE_MANAGER=
PUH_PROXY_MAINNET=0xE30Dca3047B37dc7d88849dE4A4Dc07937ad5Ab3
```

`TestnetRedeploy.s.sol` (deploys `TestnetProtocolUpgradeHandler`). The values are Stage's (Sepolia, Era chain 270), the
handler `StageRemoveGuardians.s.sol` targets too. The Era Sepolia testnet's handler `0x9B956d24…` can't be used: it isn't
a proxy, predates the getters the script reads (it reverts at `CHAIN_TYPE_MANAGER()`) and no longer owns the testnet
Bridgehub.
```bash
PRIVATE_KEY= # Deployer
CREATE3_FACTORY=0x9fBB3DF7C40Da2e5A0dE984fFE2CCB7C47cd0ABf
L1_PROTOCOL_GOVERNOR= # Stage L1 Protocol Timelock
ZKSYNC_OS_CHAIN_TYPE_MANAGER=0x73Bee414c6e006525F3CcEedf6d8004C0370502e
PUH_PROXY_TESTNET=0x8f08627524aeD610192132A425D6b9C32a1727EF
```
## Switch to the L1 protocol governance

Until the switch, a protocol upgrade starts from an L2 -> L1 message of the L2 Protocol Timelock
(`0x085b8B6407f150D62adB1EF926F7f304600ec714` on Era), proven in `startUpgrade`. After it, only the L1 Protocol Governor
(the L1 Protocol Timelock, which executes the proposals of the L1 Veto Governor) can call
`startUpgrade(UpgradeProposal)`. The rest of the upgrade flow (legal veto, approvals, delay, execution, emergency
upgrades, freezes) doesn't change.

`MainnetSwitchToL1Governance.s.sol` / `StageSwitchToL1Governance.s.sol` deploy (via CREATE2) the new
`ProtocolUpgradeHandler` implementation and the `ProtocolUpgradeHandlerStateCheck` helper (already deployed on mainnet
with the default salt), and print the `Call[]` of the protocol upgrade (ZIP) that performs the switch:

1. `ProtocolUpgradeHandlerStateCheck.checkRoles(...)`: reverts unless the handler still holds the Security Council and
   Emergency Upgrade Board the proposal was built against. A reverted execution can be retried later.
2. `ProxyAdmin.upgradeAndCall(handler, newImplementation, "")`: no re-initialization, the roles don't change.

The ZIP is the last one that goes through the L2 protocol governance: its action is `L1Messenger.sendToL1(proposal)`.
Every other immutable of the new implementation is copied from the current one, so the inputs are the handler proxy
and the L1 Protocol Governor. The script reverts if the handler already starts upgrades from L1 or the L1 Protocol
Governor has no code.

```bash
L1_PROTOCOL_GOVERNOR= # The L1 Protocol Timelock
CREATE2_FACTORY= # Optional, defaults to 0x4e59b44847b379578588920cA78FbF26c0B4956C
CREATE2_SALT= # Optional, defaults to bytes32(0)
DEPLOY_OUTPUT_TOML= # Optional, e.g. ./script-out/switch-to-l1-governance.toml
forge script scripts/MainnetSwitchToL1Governance.s.sol:MainnetSwitchToL1Governance --rpc-url $MAINNET_RPC --broadcast <signer>
```

The fork test runs the script with a `TimelockController` standing in for the L1 Protocol Timelock, passes the
generated proposal through the current `ProtocolUpgradeHandler` state machine and then starts, approves and executes an
upgrade from L1:

```bash
forge test --match-contract SwitchToL1GovernanceForkTest --fork-url $MAINNET_RPC
```

Without `--fork-url` the mainnet fork suites are reported as skipped. `RedeploySecurityCouncilForkTest` covers the
Security Council redeploy on a fork that includes the Guardians removal (ZIP-19, mainnet block 26455823). The Guardians
removal scripts and their fork test are at
[`24db0b5`](https://github.com/zksync-association/zk-governance/tree/24db0b5/l1-contracts/scripts).
