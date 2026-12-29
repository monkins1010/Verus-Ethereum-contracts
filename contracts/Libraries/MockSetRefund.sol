// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;

import "../Storage/StorageMaster.sol";

/// @dev TEST ONLY. Installed with Delegator.replacecontract, its initialize() writes one raw refunds entry:
///      refunds[KEY][CURRENCY] = VALUE. Used to seed a refund as older contracts stored it. Never deploy to production.
contract MockSetRefund is VerusStorage {

    bytes32 immutable KEY;
    address immutable CURRENCY;
    uint256 immutable VALUE;

    constructor(bytes32 key, address currency, uint256 value) {
        KEY = key;
        CURRENCY = currency;
        VALUE = value;
    }

    function initialize() external {
        refunds[KEY][CURRENCY] = VALUE;
    }
}
