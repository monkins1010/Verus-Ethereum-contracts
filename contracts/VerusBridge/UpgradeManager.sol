// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusObjects.sol";
import "../Libraries/VerusObjectsNotarization.sol";
import "../Storage/StorageMaster.sol";
import "../Libraries/BridgeHalt.sol";
import "./dsrinterface.sol";
import "./LastImportRecovery.sol";
import "./DaiCustody.sol";

contract UpgradeManager is VerusStorage {

    uint8 constant TYPE_CONTRACT = 1;
    uint8 constant TYPE_REVOKE = 2;
    uint8 constant TYPE_RECOVER = 3;
    uint8 constant TYPE_AUTO_REVOKE = 4;
    uint8 constant NUM_ADDRESSES_FOR_REVOKE = 2;
    uint8 constant PENDING = 1;
    uint8 constant COMPLETE = 2;
    uint8 constant UPGRADE_IN_PROCESS = 3;
    uint8 constant ERROR = 4;
    uint8 constant REQUIREDAMOUNTOFVOTES = 100;
    uint8 constant WINNINGAMOUNT = 25;

    // Addresses of the contracts that live at slots 11 and 12 — baked in at deploy time
    // so that initialize() can extend the shared contracts[] array correctly.
    address immutable PENDING_IMPORTS_ADDR;
    address immutable IMPORTS_ADDR;
    address immutable SELF;

    // keccak256(abi.encodePacked(address[10])) of the contracts the upgrade must have installed in slots 0-9 by the
    // time this contract's initialize() runs. The upgrade loop deployed on mainnet replaces slots 0..10 in order, so
    // when it reaches slot 10 (this contract) slots 0-9 are final. Zero disables the check; it is only accepted off
    // mainnet (local and selective test deploys).
    bytes32 immutable EXPECTED_SLOTS_HASH;

    uint256 constant ETHEREUM_MAINNET_CHAINID = 1;
    uint256 constant FIRST_EXTENSION_SLOTS = 10;   // slots 0-9 are checked; slot 10 is this contract

    // ── Custody ledgers set at the mainnet upgrade (review H2) ───────────────────────────────────────────────
    // verusToERC20mapping[currency].tokenIndex, in Verus 8-decimal units, set to the supply that remains on Verus
    // after the clean-up: total_currencies_remaining in docs/adjustment-reports-1208-dryrun/postvrsc-report-final.json
    // (run of 08.12.2026, heights 2549420-4354016). Currency i-addresses are from docs/i_addresses_as_hex.md.
    // Bridge.vETH (i3f7tSctFkiPpiedY8QR5Tep9p4qDVebDx, 0x0200EbbD...) is not set: it is Verus-owned and minted on
    // payout, so its tokenIndex is never read or debited.
    // The DAI in the DSR above DAI_LEDGER is sent to VERUS_RECOVERY_WALLET (see _recoverSurplusDai).
    address constant TBTC_IADDRESS    = 0xf87F6d4412dAd7c4452e8293850Df5327f02C308; // iS8TfRPfVpKo5FVfSUzfHBQxo9KuzpnqLU
    address constant VETH_IADDRESS    = 0x454CB83913D688795E237837d30258d11ea7c752; // i9nwxtKuVYX4MSbeULLiK2ttVi6rUEhh4X
    address constant DAI_IADDRESS     = 0x8b72F1c2D326d376aDd46698E385Cf624f0CA1dA; // iGBs4DWztRNvNEJBt4mqHszLxfKTNHTkhM
    address constant MKR_IADDRESS     = 0x65b5AaC6A4aa0Eb656AB6B8812184e7545b6A221; // iCkKJuJScy4Z6NSDK7Mt42ZAB2NEnAE1o4
    address constant VUSDC_IADDRESS   = 0x1Bd15cDbf0B5B8c9CC361FFBaf6D76cc2CdfD667; // i61cV2uicKSi1rSMQCBNQeSYC3UAi9GVzd
    address constant VUSDT_IADDRESS   = 0x4558cEf7FB1211e71ea8023AE17227b7B7f4A7fd; // i9oCSqKALwJtcv49xUKS2U2i79h1kX6NEY
    address constant EURC_IADDRESS    = 0x5E5C332015F474eDb997880464dd55B7026b446D; // iC5TQFrFXSYLQGkiZ8FYmZHFJzaRF5CYgE
    address constant SCRVUSD_IADDRESS = 0x452f102516dd810B49B1b652E339c7563821415E; // i9nLSK4S1U5sVMq4eJUHR1gbFALz56J9Lj

    uint256 constant TBTC_LEDGER      = 7253013;        //       0.07253013 tBTC
    // vETH from the report. The ledger is set to this plus the ETH the Delegator holds when the upgrade executes
    // (see _setCustodyLedgers), so deposits made until then are counted.
    // Plus the 0.00401014 vETH of fees in pending export e26e270d, burned on Verus at export and paid from this ledger.
    uint256 constant VETH_LEDGER      = 136434308 + 401014; //   1.36434308 + 0.00401014 vETH
    uint256 constant DAI_LEDGER       = 66756988868;    //     667.56988868 DAI
    uint256 constant MKR_LEDGER       = 35969086;       //       0.35969086 MKR
    uint256 constant VUSDC_LEDGER     = 14956975969;    //     149.56975969 vUSDC
    uint256 constant VUSDT_LEDGER     = 7859798727;     //      78.59798727 vUSDT
    uint256 constant EURC_LEDGER      = 3147567412;     //      31.47567412 EURC
    uint256 constant SCRVUSD_LEDGER   = 9278437026;     //      92.78437026 scrvUSD

    // Receives the DAI held in the DSR above what is owed to Verus when the mainnet upgrade runs.
    address constant VERUS_RECOVERY_WALLET = 0xF9AB28cB7b72B518e6a351FbdaBe69362cBC1A74;
    // Mainnet MakerDAO Pot and DaiJoin, as in migrations/setup.js.
    address constant DAI_POT  = 0x197E90f9FAD81970bA7976f33CbD77088E5D7cf7;
    address constant DAI_JOIN = 0x9759A6Ac90977b93B58547b4A71c78317f391A28;

    // VDXF route keys — must match the constants in PendingImports.sol
    bytes32 constant GET_PENDING_IMPORTS_VDXF_KEY         = keccak256("getPendingImports");
    bytes32 constant GET_PENDING_IMPORT_COUNT_VDXF_KEY    = keccak256("getPendingImportCount");
    bytes32 constant PENDING_IMPORTS_CONTRACT_INDEX_KEY     = keccak256("PendingImports.contract.index");
    bytes32 constant IMPORTS_CONTRACT_INDEX_KEY           = keccak256("Imports.contract.index");
    bytes32 constant APPROVE_OR_REJECT_IMPORT_VDXF_KEY    = keccak256("approveOrRejectAcceptedImport");
    bytes32 constant EXECUTE_TIMED_OUT_IMPORT_VDXF_KEY    = keccak256("executeTimedOutImport");
    bytes32 constant IS_BRIDGE_PAUSED_VDXF_KEY            = keccak256("isBridgePaused");
    bytes32 constant GET_NOTARY_IADDRESS_VDXF_KEY         = keccak256("getNotaryIAddress");
    bytes32 constant SUBMIT_UNHALT_VOTE_VDXF_KEY          = keccak256("submitUnhaltVote");
    // Must match PendingImports.INITIALIZED_PREFIX.
    bytes32 constant PENDING_IMPORTS_INITIALIZED_PREFIX   = keccak256("PendingImports.initialized");

    event contractUpdated(bool);
    event BridgeTemporarilyHalted();
    event CustodyLedgerSet(address indexed currency, uint256 previous, uint256 current);
    event DaiHoldingsSet(uint256 previousWei, uint256 currentWei);
    event DaiRecovered(address indexed recipient, uint256 amountWei);
    event NotaryFeesWrittenOff(uint256 amount);
    event LastImportRestored();

    /// @param expectedSlots The addresses slots 0-9 must hold when initialize() runs, in slot order, or an empty
    ///        array to skip the check (refused on Ethereum mainnet). Voters can read them from the constructor
    ///        arguments, and compare expectedSlotsHash() with the package they vote for.
    constructor(address PendingImports, address imports, address[] memory expectedSlots) {
        require(expectedSlots.length == FIRST_EXTENSION_SLOTS ||
                (expectedSlots.length == 0 && block.chainid != ETHEREUM_MAINNET_CHAINID), "UM: expected slots");
        PENDING_IMPORTS_ADDR = PendingImports;
        IMPORTS_ADDR       = imports;
        SELF               = address(this);
        EXPECTED_SLOTS_HASH = expectedSlots.length == 0 ? bytes32(0) : keccak256(abi.encodePacked(expectedSlots));
    }

    /// @notice Values built into this contract that the upgrade vote does not cover directly (review L4).
    function upgradeTargets() external view returns (address pendingImports, address imports, bytes32 expectedSlotsHash) {
        return (PENDING_IMPORTS_ADDR, IMPORTS_ADDR, EXPECTED_SLOTS_HASH);
    }

    /// @notice Extends the shared contracts[] array to include PendingImports (slot 11)
    ///         and Imports (slot 12), and registers their VDXF dispatch routes.
    ///         Called via delegatecall by Delegator.replacecontract() or by
    ///         checkValidContractUpgrade() whenever the UpgradeManager is itself upgraded.
    ///
    ///         When contracts.length == 11 (first extension, i.e. the upgrade from the 11-contract deployment):
    ///           1. checks that slots 0-9 hold the expected package and that all 13 slots hold code, and reverts
    ///              otherwise, which reverts the whole upgrade (review H1, L4);
    ///           2. pushes both addresses, registers all VDXF route keys, and records the slot-index keys;
    ///           3. rebuilds the halt flags from halt state the new contracts understand (review M2);
    ///           4. on Ethereum mainnet, sets the custody ledgers to the post-clean-up amounts (review H2),
    ///              sends the DAI in the DSR above the DAI owed to Verus to VERUS_RECOVERY_WALLET, zeroes the
    ///              notary fee pool, and points the last-import record back at the last real export imported (import halt finding 2).
    ///         When contracts.length == 12: pushes only Imports (slot 12).
    ///         When contracts.length >= 13: no-op — upgrade loop handles replacements.
    function initialize() external {
        if (contracts.length == 11) {
            _checkUpgradePackage();
            contracts.push(PENDING_IMPORTS_ADDR);
            contracts.push(IMPORTS_ADDR);
            storageGlobal[GET_PENDING_IMPORTS_VDXF_KEY]      = abi.encode(uint256(11));
            storageGlobal[GET_PENDING_IMPORT_COUNT_VDXF_KEY] = abi.encode(uint256(11));
            storageGlobal[APPROVE_OR_REJECT_IMPORT_VDXF_KEY] = abi.encode(uint256(11));
            storageGlobal[EXECUTE_TIMED_OUT_IMPORT_VDXF_KEY] = abi.encode(uint256(11));
            storageGlobal[IS_BRIDGE_PAUSED_VDXF_KEY]         = abi.encode(uint256(11));
            storageGlobal[GET_NOTARY_IADDRESS_VDXF_KEY]      = abi.encode(uint256(11));
            storageGlobal[PENDING_IMPORTS_CONTRACT_INDEX_KEY]   = abi.encode(uint256(11));
            storageGlobal[SUBMIT_UNHALT_VOTE_VDXF_KEY]       = abi.encode(uint256(11));
            storageGlobal[IMPORTS_CONTRACT_INDEX_KEY]         = abi.encode(uint256(12));
            // PendingImports is pushed, not installed through its initialize(): spend that one run here so it
            // can never be triggered later.
            storageGlobal[keccak256(abi.encodePacked(PENDING_IMPORTS_INITIALIZED_PREFIX, PENDING_IMPORTS_ADDR))] = abi.encodePacked(uint8(1));

            // PendingImports.initialize() is skipped above, so the halt flags are rebuilt here instead.
            _rebuildHaltFlags();

            if (block.chainid == ETHEREUM_MAINNET_CHAINID) {
                _setCustodyLedgers();
                if (LastImportRecovery.restore(lastImportInfo)) emit LastImportRestored();
            }
        } else if (contracts.length == 12) {
            contracts.push(IMPORTS_ADDR);
            storageGlobal[IMPORTS_CONTRACT_INDEX_KEY] = abi.encode(uint256(12));
        }
        // contracts.length >= 13: fully extended; upgrade loop handles replacements.
    }

    /// @dev Review H1. Vote counting moved from slot 9 to slot 4 and the data between them changed, so a package
    ///      that replaces only one of them, or leaves out any slot of this release, ends upgrade voting for good.
    ///      The deployed upgrade loop requires initialize() to succeed, so reverting here aborts the whole upgrade
    ///      and leaves the 11 deployed contracts in place.
    function _checkUpgradePackage() private view {
        require(contracts[uint(VerusConstants.ContractType.UpgradeManager)] == SELF, "UM: not in slot 10");

        address[] memory slots = new address[](FIRST_EXTENSION_SLOTS);
        for (uint i = 0; i < FIRST_EXTENSION_SLOTS; i++) {
            slots[i] = contracts[i];
            require(slots[i].code.length != 0, "UM: slot without code");
        }
        if (EXPECTED_SLOTS_HASH != bytes32(0)) {
            require(keccak256(abi.encodePacked(slots)) == EXPECTED_SLOTS_HASH, "UM: package mismatch");
        } else {
            require(block.chainid != ETHEREUM_MAINNET_CHAINID, "UM: package unchecked");
        }
        // A call to an address without code succeeds, so a wrong slot 11 or 12 would silently drop imports (L4).
        require(PENDING_IMPORTS_ADDR.code.length != 0 && IMPORTS_ADDR.code.length != 0, "UM: slot 11/12 without code");
    }

    /// @dev Review M2. The deployed contracts write the halt flag word directly (notary revocations and
    ///      haltBridge); the new ones derive it from BridgeHalt state keys, which are empty at the upgrade, and can
    ///      no longer clear a flag word they did not derive. A halt in force, or a revoked count at the new
    ///      threshold, is carried over as the temporary halt, which notaries can lift with submitUnhaltVote. The
    ///      flag word is then rebuilt, which also drops the old HALT_NOTARIZATIONS bit: the new contracts never
    ///      stop notarizations, because upgrade votes ride in them.
    function _rebuildHaltFlags() private {
        uint256 revoked;
        for (uint i = 0; i < notaries.length; i++) {
            if (notaryAddressMapping[notaries[i]].state == VerusConstants.NOTARY_REVOKED) {
                revoked++;
            }
        }
        if (claimableFees[VerusConstants.VDXF_DISABLE_CONTRACT_KEY] != 0 ||
                (notaries.length > 0 && revoked >= BridgeHalt.revokedHaltThreshold(notaries.length))) {
            BridgeHalt.enterTemporaryHalt(storageGlobal, claimableFees);
            emit BridgeTemporarilyHalted();
        }
        BridgeHalt.refreshFlags(storageGlobal, claimableFees);
    }

    /// @dev Review H2. Every currency set here must already be mapped as held in custody on Ethereum
    ///      (MAPPING_ETHEREUM_OWNED); anything else means a wrong address, and reverts the upgrade.
    function _setCustodyLedgers() private {
        _setCustodyLedger(TBTC_IADDRESS,    TBTC_LEDGER);
        // Runs by delegatecall, so address(this) is the Delegator. Wei to 8-decimal units, rounded down.
        _setCustodyLedger(VETH_IADDRESS,    VETH_LEDGER + address(this).balance / VerusConstants.SATS_TO_WEI_STD);
        _setCustodyLedger(MKR_IADDRESS,     MKR_LEDGER);
        _setCustodyLedger(VUSDC_IADDRESS,   VUSDC_LEDGER);
        _setCustodyLedger(VUSDT_IADDRESS,   VUSDT_LEDGER);
        _setCustodyLedger(EURC_IADDRESS,    EURC_LEDGER);
        _setCustodyLedger(SCRVUSD_IADDRESS, SCRVUSD_LEDGER);

        _recoverSurplusDai();
        _writeOffNotaryFees();
    }

    /// @dev Zeroes the notary fee pool, and the entry at key zero that claimfees() adds to it: no funds back them. Fees
    ///      owed to addresses are written off by their storage key instead (see VersionedKey).
    function _writeOffNotaryFees() private {
        emit NotaryFeesWrittenOff(
            claimableFees[VerusConstants.VDXF_SYSTEM_NOTARIZATION_NOTARYFEEPOOL] + claimableFees[bytes32(0)]);
        delete claimableFees[VerusConstants.VDXF_SYSTEM_NOTARIZATION_NOTARYFEEPOOL];
        delete claimableFees[bytes32(0)];
    }

    /// @dev Leaves in the DSR the DAI owed to Verus, DAI_LEDGER plus the ledger of any other currency mapped to DAI
    ///      (a claim on the same DSR position), and moves the rest, interest included, to VERUS_RECOVERY_WALLET. The
    ///      DAI ledger, VDXF_SYSTEM_DAI_HOLDINGS (the DAI owed, in wei; it had drifted) and VDXFID_DAI_DSR_SUPPLY (the
    ///      DSR shares) are set to what is left. If the DSR holds less than is owed, or the transfer fails, the whole
    ///      upgrade reverts.
    function _recoverSurplusDai() private {
        _setCustodyLedger(DAI_IADDRESS, DAI_LEDGER);
        uint256 holdings = (DAI_LEDGER + DaiCustody.aliasLedger(verusToERC20mapping, tokenList, DAI_IADDRESS))
            * VerusConstants.SATS_TO_WEI_STD;

        (uint256 amount, uint256 sharesKept) =
            DaiCustody.withdrawAbove(DAI_POT, DAI_JOIN, VERUS_RECOVERY_WALLET, holdings);
        emit DaiRecovered(VERUS_RECOVERY_WALLET, amount);

        claimableFees[VerusConstants.VDXFID_DAI_DSR_SUPPLY] = sharesKept;
        emit DaiHoldingsSet(claimableFees[VerusConstants.VDXF_SYSTEM_DAI_HOLDINGS], holdings);
        claimableFees[VerusConstants.VDXF_SYSTEM_DAI_HOLDINGS] = holdings;
    }

    function _setCustodyLedger(address currency, uint256 amount) private {
        VerusObjects.mappedToken storage mapping_ = verusToERC20mapping[currency];
        require(mapping_.flags & VerusConstants.MAPPING_ETHEREUM_OWNED != 0, "UM: ledger currency not in custody");
        emit CustodyLedgerSet(currency, mapping_.tokenIndex, amount);
        mapping_.tokenIndex = amount;
    }

    function upgradeContracts(bytes calldata data) external payable returns (uint8) {

        require(msg.value == 0, "Upgrade does not accept ETH");

        VerusObjects.upgradeInfo memory _newContractPackage;

        (_newContractPackage) = abi.decode(data, (VerusObjects.upgradeInfo));

        checkValidContractUpgrade(_newContractPackage);
            
        return PENDING; 
    }

    function checkValidContractUpgrade(VerusObjects.upgradeInfo memory _newContractPackage) private {

        bytes memory be; 
        address contractsHash;
        uint256 contractsLength;

        contractsLength = contracts.length;

        require(saltsUsed[_newContractPackage.salt] == false, "salt Already used");
        saltsUsed[_newContractPackage.salt] = true;

        require(contractsLength == _newContractPackage.contracts.length, "Input contracts wrong length");
        
        for (uint i = 0; i < contractsLength; i++)
        {
            be = abi.encodePacked(be, _newContractPackage.contracts[i]);
        }

        be = abi.encodePacked(be, uint8(_newContractPackage.upgradeType), _newContractPackage.salt);

        contractsHash = address(uint160(uint256(keccak256(be))));

        require(contractsHash != address(0), "Invalid contract hash");

        uint256 voteStart = successfulVoteHashes[contractsHash];

        // If the vote on the hash has already been used, then we can't use it again. Votes older than 20 days have expired.
        if (getVoteCount(contractsHash) > WINNINGAMOUNT && voteStart != VerusConstants.MAX_UINT256
                && voteStart != 0 && (block.timestamp - voteStart) <= (VerusConstants.SECONDS_IN_DAY * 20)) {
            
            // Set the upgrade hash address as used
            successfulVoteHashes[contractsHash] = VerusConstants.MAX_UINT256;

            // reset the rolling votes to default viewer.
            rollingVoteIndex = VerusConstants.DEFAULT_INDEX_VALUE;
            for (uint i = 0; i < VerusConstants.VOTE_LENGTH; i++)
            {
                if (rollingUpgradeVotes[i] != address(0)) {
                    rollingUpgradeVotes[i] = address(0);
                }
            }

            for (uint j = 0; j < contractsLength; j++)
            {       
                if (contracts[j] != _newContractPackage.contracts[j]) {
                    contracts[j] = _newContractPackage.contracts[j];
                    //NOTE: Upgraded contracts must have a initialize() function to be present!
                    (bool success,) = _newContractPackage.contracts[j].delegatecall{gas: 3000000}(abi.encodeWithSignature("initialize()"));
                    require(success);
                }
            }
        } else {
            revert();
        }
    }

    function bytesToString (bytes memory input) private pure returns (bytes memory output)
    {
        bytes memory _string = new bytes(input.length * 2);
        bytes memory HEX = "0123456789abcdef";

        for(uint i = 0; i < input.length; i++) 
        {
            _string[i*2] = HEX[uint8(input[i] >> 4)];
            _string[1+i*2] = HEX[uint8(input[i] & 0x0f)];
        }
        return _string;
    }

    function getVoteCount(address contractsHash) public view returns (uint) {

        uint countOfAgreedVotes;
        uint256 votesLength;

        votesLength = VerusConstants.VOTE_LENGTH;
        
        for(uint i = 0; i < votesLength; i++) 
        {
            if (contractsHash == rollingUpgradeVotes[i])
                countOfAgreedVotes++;
        }

        return countOfAgreedVotes;
    }

    function recoverSigner(bytes32 _h, uint8 _v, bytes32 _r, bytes32 _s) private pure returns (address) {

        return ecrecover(_h, _v, _r, _s);
    }

    function writeCompactSize(uint newNumber) public pure returns(bytes memory) {
        bytes memory output;
        if (newNumber < uint8(253))
        {   
            output = abi.encodePacked(uint8(newNumber));
        }
        else if (newNumber <= 0xFFFF)
        {   
            output = abi.encodePacked(uint8(253),uint8(newNumber & 0xff),uint8(newNumber >> 8));
        }
        else if (newNumber <= 0xFFFFFFFF)
        {   
            output = abi.encodePacked(uint8(254),uint8(newNumber & 0xff),uint8(newNumber >> 8),uint8(newNumber >> 16),uint8(newNumber >> 24));
        }
        else 
        {   
            output = abi.encodePacked(uint8(255),uint8(newNumber & 0xff),uint8(newNumber >> 8),uint8(newNumber >> 16),uint8(newNumber >> 24),uint8(newNumber >> 32),uint8(newNumber >> 40),uint8(newNumber >> 48),uint8(newNumber >> 56));
        }
        return output;
    }
}