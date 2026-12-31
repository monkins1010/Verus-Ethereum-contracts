# Post-upgrade contract clean-up

This note is for whoever changes a bridge contract after the upgrade from 11 to 13 contracts has run on Ethereum mainnet. That upgrade carried one-time set-up code: a package check, extending the contract list, rebuilding the halt flags, and setting the custody ledgers, and sending the DAI held in the DSR above what is owed to Verus to the recovery wallet. Once it has run, that code has no further use, and some of it would do harm if a contract carrying it were deployed again. This note lists what to remove, what must stay, and how to check the result.

A "slot" below is a position in the Delegator's `contracts[]` array, numbered by `VerusConstants.ContractType`: 0 TokenManager to 10 UpgradeManager, 11 PendingImports, 12 Imports.

## Before you remove anything

Confirm on mainnet that the upgrade ran. Read these from the Delegator `0x71518580f36FeCEFfE0721F06bA4703218cD7F63`:

| Check | Expected |
| --- | --- |
| `contracts(11)` and `contracts(12)` | PendingImports and Imports addresses (the call reverts if the list is still 11 long) |
| Events in the upgrade transaction | 8 × `CustodyLedgerSet`, 1 × `DaiRecovered`, 1 × `DaiHoldingsSet`, 1 × `NotaryFeesWrittenOff` |
| `verusToERC20mapping(<currency>).tokenIndex` | The values in `UpgradeManager.sol`; vETH is `VETH_LEDGER` plus the Delegator's ETH balance at the upgrade |
| `claimableFees(VDXF_SYSTEM_DAI_HOLDINGS)` | (`DAI_LEDGER` + the `tokenIndex` of any other currency mapped to the DAI ERC-20) `× 10^10`, adjusted by any later DAI deposits, payouts and burns |
| `pie(Delegator)` on the DSR Pot `0x197E90f9FAD81970bA7976f33CbD77088E5D7cf7` | Equal to `claimableFees(VDXFID_DAI_DSR_SUPPLY)`, and worth the DAI holdings above plus interest since the upgrade. The rest of the DAI went to `VERUS_RECOVERY_WALLET`, `0xF9AB28cB7b72B518e6a351FbdaBe69362cBC1A74` |

Until all of these hold, leave the code as it is.

## Remove: `UpgradeManager.sol` (slot 10)

All of the following ran once, inside `initialize()` when `contracts.length == 11`. On mainnet the list is now 13 long, so this branch can no longer run there. Remove it anyway, for two reasons:

- **A fresh deployment on chain id 1 would break.** `2_deploy_contracts.js` creates a Delegator with 11 contracts and then calls `replacecontract(UpgradeManager, 10)`. That would run the mainnet ledger code against a new Delegator, where tBTC, USDC, USDT, EURC and scrvUSD are not mapped, so `_setCustodyLedger` reverts and the deployment fails. If the mappings did exist, it would write the clean-up amounts into a bridge they do not belong to.
- **It is dead weight.** The constants and helpers make the contract larger and harder to review.

| Remove | Where | Notes |
| --- | --- | --- |
| Custody ledger constants | the `*_IADDRESS` and `*_LEDGER` constants and the comment block above them | The amounts are recorded in the upgrade's `CustodyLedgerSet` events and in this repository's history. |
| `_setCustodyLedgers()`, `_setCustodyLedger()`, `_recoverSurplusDai()` and `_writeOffNotaryFees()`, with `VERUS_RECOVERY_WALLET`, `DAI_POT` and `DAI_JOIN` | private functions and constants | Includes the vETH line that adds `address(this).balance` and the transfer of surplus DSR DAI to the recovery wallet. `DaiCustody.sol`, `MockDaiCustody.sol` and their tests go with it. |
| `event CustodyLedgerSet`, `event DaiHoldingsSet`, `event DaiRecovered`, `event NotaryFeesWrittenOff` | event declarations | Off-chain tools reading past logs need the ABI of the old build, not the current one. |
| The `block.chainid == ETHEREUM_MAINNET_CHAINID` call in `initialize()` | inside the `contracts.length == 11` branch | |
| `_checkUpgradePackage()`, `EXPECTED_SLOTS_HASH`, `FIRST_EXTENSION_SLOTS`, `upgradeTargets()` | package check | They only guard the 11 → 13 step. See "If a future upgrade changes an interface" below. |
| `ETHEREUM_MAINNET_CHAINID` | constant | Unused once the two items above are gone. |
| `_rebuildHaltFlags()`, `event BridgeTemporarilyHalted` in this contract, and the `BridgeHalt.sol` import | halt carry-over | Only needed to translate the flag word written by the old contracts. From now on the halt state is kept by `PendingImports` and `NotaryTools`. |
| The whole `contracts.length == 11` and `contracts.length == 12` branches | `initialize()` | Leave `function initialize() external {}`. |
| The `PENDING_IMPORTS_ADDR` and `IMPORTS_ADDR` immutables and the constructor arguments | constructor | Only used by the branches above. The route keys (`GET_PENDING_IMPORTS_VDXF_KEY` and so on) can go too if nothing else in the contract reads them. |

After this, the constructor takes no arguments. Update the deployment scripts to match:

- `migrations/2_deploy_contracts.js`: deploy `UpgradeManager` with no arguments. A fresh deployment then needs another way to append slots 11 and 12 and register the routes (see "Fresh deployments" below).
- `migrations/3_deploy_selective.js`: remove the `PENDING_IMPORTS_ADDRESS`, `IMPORTS_ADDRESS` and `EXPECTED_SLOTS` handling for index 10.

## Keep: these are fixes, not one-time code

Do not undo these when cleaning up. They correct how the contracts behave from now on.

| Keep | Where | Why |
| --- | --- | --- |
| `daiSurplus()` | `VerusCrossChainExport.sol` (slot 3) | `burnFees` measures the DAI above `VDXF_SYSTEM_DAI_HOLDINGS`, the sum of the ledgers of every currency mapped to the DAI ERC-20. Do not measure against the canonical DAI ledger alone: deposits under any other DAI currency would be burned as interest while still owed (EVM-20261226-MONKINS-DAI). The holdings figure had drifted by about 22,000 DAI before the upgrade, so this relies on the upgrade having reset it. |
| `daiSurplus` call in `burnFees` | `CreateExports.sol` (slot 5) | Same fix, caller side. Also freed bytes: CreateExports had 24 bytes spare and now has 96. |
| The `holdings > wad ? holdings - wad : 0` subtraction in `exit()` | `VerusCrossChainExport.sol` | DSR withdrawals round up by a few wei. Debiting the amount requested, as the ledgers do, keeps holdings equal to their sum. |
| `VersionedKey` | `Imports.sol`, `VerusNotarizer.sol`, `SubmitImports.sol` (slots 12, 4, 8) | Fees and refunds owed to an address are stored under a key with version 1 in the top byte (`1 << 248 \| key`). Amounts stored before the upgrade are under the key without it. They are written off, as no funds back them: claims do not read that key, and the address's next credit deletes it. Without this, written-off amounts become claimable again. Off-chain readers of `claimableFees` and `refunds` must use the versioned key. `sendfees` and `claimRefund` still take the address without a version. System entries such as the notary fee pool are not versioned. |
| `RESTITUTION_COMPLETE_KEY`, `_sendRestitutionShare()` and `_restitutionComplete()` | `ExportManager.sol`, `Imports.sol` (slots 7, 12) | Send 0.001 of the 0.003 ETH send fee (the other 0.002 is exported to Verus) and the exporter's third of the import fees to the restitution token. The three years count from the deployment of the installed `Imports` contract, so replacing `Imports` before the switch restarts them. The switch itself is stored and survives upgrades. |
| Ledger-based burnable amount | `Verusbridgekeeper/utilities/burndai.js` | Must match `burnFees`. |
| The `PendingImports.initialize()` body | `PendingImports.sol` (slot 11) | It is not one-time code: each newly installed PendingImports lifts a permanent halt and repoints the notary vote routes. It runs once per deployed address, on its own. |
| `function initialize() external {}` in every contract | all 13 contracts | The upgrade loop calls `initialize()` on every contract it installs and requires it to succeed. A contract without it reverts the whole upgrade. |

`VerusCrossChainExport.initialize()` still holds the commented-out DSR set-up (`vat.hope`, `approve`). That ran against the Delegator long ago and is stored there. The comments can be deleted; the body must stay empty.

## Fresh deployments

Once the one-time code is gone, `UpgradeManager.initialize()` no longer extends the list from 11 to 13, so `2_deploy_contracts.js` can no longer build a 13-contract bridge on its own. For test networks and any new deployment, choose one:

- Have the `Delegator` constructor accept 13 addresses and set `VerusConstants.NUMBER_OF_CONTRACTS` to 13. This changes the Delegator, which is never upgraded on mainnet, so it only affects new deployments. Register the routes in the deployment script, or in a `PendingImports.initialize()` that does so when the route keys are empty.
- Keep a separate test-only "extender" contract that is installed in slot 10 once and then replaced. It must never be part of a mainnet package.

## If a future upgrade changes an interface

The package check existed because of H1 in the release-readiness review: vote counting moved from NotarizationSerializer (slot 9) to VerusNotarizer (slot 4), and what slot 9 returns to slot 4 grew from 5 to 7 values. A package that replaced only one of the two would have ended upgrade voting for good.

If a later release changes what one contract passes to another, especially among slots 4, 9 and 10 (notarization, votes, upgrades), add a similar check to that release's `initialize()`, and remove it again afterwards following this note. The deployed upgrade loop calls `initialize()` in slot order 0 → 12, so a check placed in the highest slot that changes sees every lower slot already installed.

## Check after cleaning up

1. Compile, and confirm every contract is under 24,576 bytes. SubmitImports has 33 bytes spare and CreateExports 96.
2. Confirm every contract still has `initialize()`, and that `initialize()` on a 13-slot Delegator changes no storage.
3. Run `truffle test test/endpoints.js test/bridgeHalt.js test/auditFixes.js test/notarizationVote.js --network development --to 2`.
4. Rehearse the upgrade on a mainnet fork, driven by the deployed UpgradeManager, as was done for this release: forge the votes in storage, call `Delegator.upgradeContracts`, and compare `contracts`, the ledgers, the halt flags and `VDXF_SYSTEM_DAI_HOLDINGS` before and after.
