// SPDX-License-Identifier: MIT
// Bridge between ethereum and verus

pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusObjects.sol";
import "../Libraries/VerusConstants.sol";

library LastImportRecovery {

    // The July 2026 exploit import left the last-import record pointing at an export that does not exist on Verus,
    // ending at this height. No later export can import while it stands.
    uint32 constant EXPLOIT_RECORD_HEIGHT = 4162638;

    // Export 7bdd56c5 (source 4162345-4162637, output 0), the last real export imported, as Ethereum tx 0x42606a07.
    bytes32 constant LAST_EXPORT_TXID = 0x38595f768572f742e4df0957c9bd13844d69e1d8e10720aa63ae7623c556dd7b;
    bytes32 constant LAST_EXPORT_TRANSFERS_HASH = 0xee590d6216217cd2f25498fdf824a13ac983e305cd99da462dd6b3fd8308a439;
    uint32 constant LAST_EXPORT_HEIGHT = 4162637;

    function restore(mapping(bytes32 => VerusObjects.lastImportInfo) storage records) internal returns (bool) {
        if (records[VerusConstants.SUBMIT_IMPORTS_LAST_TXID].height != EXPLOIT_RECORD_HEIGHT) return false;
        records[VerusConstants.SUBMIT_IMPORTS_LAST_TXID] =
            VerusObjects.lastImportInfo(LAST_EXPORT_TRANSFERS_HASH, LAST_EXPORT_TXID, 0, LAST_EXPORT_HEIGHT);
        return true;
    }
}
