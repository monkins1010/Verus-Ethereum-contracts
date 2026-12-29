// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;

/// @notice Storage keys for amounts owed to an address in claimableFees and refunds, with a version in the top byte:
///         1 << 248 | key. Amounts stored before versions existed are under the key without it. They are written off,
///         as no funds back them: claims read only the versioned key, and the first new credit deletes the old entry.
///         Only the balances of addresses are versioned; system entries in claimableFees (notary pool, reserves, halt
///         flags) are not. No unversioned key of an address uses the top byte, so the two can never meet.
library VersionedKey {

    uint256 constant VERSION = 1 << 248;

    function current(bytes32 key) internal pure returns (bytes32) {
        return bytes32(uint256(key) | VERSION);
    }

    /// @dev Adds `amount` to the versioned entry of `key`. If that is empty, a written-off entry is deleted first.
    function credit(mapping(bytes32 => uint256) storage balances, bytes32 key, uint256 amount) internal {
        bytes32 versioned = current(key);
        uint256 balance = balances[versioned];
        if (balance == 0 && balances[key] != 0) delete balances[key];
        balances[versioned] = balance + amount;
    }

    /// @dev The same for refunds, which are kept per currency.
    function credit(
        mapping(bytes32 => mapping(address => uint256)) storage balances, bytes32 key, address currency, uint256 amount
    ) internal {
        bytes32 versioned = current(key);
        uint256 balance = balances[versioned][currency];
        if (balance == 0 && balances[key][currency] != 0) delete balances[key][currency];
        balances[versioned][currency] = balance + amount;
    }
}
