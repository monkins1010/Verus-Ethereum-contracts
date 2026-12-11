// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Storage/StorageMaster.sol";
import "../VerusBridge/LastImportRecovery.sol";
import "../MMR/VerusProof.sol";

/// @dev TEST ONLY. Runs LastImportRecovery.restore and VerusProof.checkExportAndTransfers against its own storage.
///      Never deploy to production.
contract MockLastImportRecovery is VerusStorage {
    function setRecord(bytes32 hashOfTransfers, bytes32 txid, uint32 txoutnum, uint32 height) external {
        lastImportInfo[VerusConstants.SUBMIT_IMPORTS_LAST_TXID] =
            VerusObjects.lastImportInfo(hashOfTransfers, txid, txoutnum, height);
    }

    function restore() external returns (bool) {
        return LastImportRecovery.restore(lastImportInfo);
    }

    function checkExport(address verusProof, VerusObjects.CReserveTransferImport calldata imp, bytes32 hashOfTransfers)
        external returns (uint128 heightsAndTXNum)
    {
        (bool ok, bytes memory ret) = verusProof.delegatecall(
            abi.encodeWithSelector(VerusProof.checkExportAndTransfers.selector, imp, hashOfTransfers));
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        (heightsAndTXNum,,,) = abi.decode(ret, (uint128, uint176, uint176, uint176));
    }
}
