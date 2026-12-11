// SPDX-License-Identifier: MIT
// Bridge between ethereum and verus

pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusObjects.sol";
import "./VerusMMR.sol";

library VerusBlockProof {

    uint8 constant BRANCH_MMRBLAKE_NODE = 2;
    uint8 constant TYPE_PBAAS = 2;
    uint8 constant NUM_TX_PROOFS = 3;
    // every Verus block since solution version 9 (4 Dec 2026) carries this proof version
    uint8 constant VERSION_TXHASH_CAP_DOUBLE = 3;

    // Mirrors CPartialTransactionProof::IsChainProof: tx-in-block, block bridge and power-node branches,
    // with each branch's extra hashes fixed by its type as the daemon does.
    function validate(VerusObjects.CPtransactionproof memory p) internal pure {
        require(p.version == VERSION_TXHASH_CAP_DOUBLE && p.typeC == TYPE_PBAAS && p.txproof.length == NUM_TX_PROOFS);
        for (uint8 i = 0; i < NUM_TX_PROOFS; i++) {
            uint8 extra = i == 2 ? 1 : 0;
            VerusObjects.CMerkleBranch memory b = p.txproof[i].proofSequence;
            require(p.txproof[i].branchType == BRANCH_MMRBLAKE_NODE + extra && b.extraHashes == extra);
            if (i > 0) {
                (, uint64 len) = VerusMMR.GetMMRProofIndex(b.nIndex, b.nSize, extra);
                require(len == b.branch.length);
            }
        }
    }
}
