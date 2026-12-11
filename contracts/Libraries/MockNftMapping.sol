// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;
pragma abicoder v2;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "../Storage/StorageMaster.sol";
import "../MMR/VerusBlockProof.sol";
import "./VerusConstants.sol";

/// @dev TEST ONLY. A plain ERC721 anyone can mint. Never deploy to production.
contract MockERC721 is ERC721 {
    constructor() ERC721("MockNFT", "MNFT") {}
    function mint(address to, uint256 tokenId) external { _mint(to, tokenId); }
}

/// @dev TEST ONLY. Installed with Delegator.replacecontract, its initialize() writes a token mapping directly, as one
///      recorded before duplicate checks existed would be. Never deploy to production.
contract MockMapNft is VerusStorage {
    address immutable IADDRESS;
    address immutable NFT;
    uint8 immutable FLAGS;
    uint256 immutable TOKEN_ID;
    uint64 immutable TOKEN_INDEX;
    constructor(address iaddress, address nft, uint8 flags, uint256 tokenId, uint64 tokenIndex) {
        IADDRESS = iaddress;
        NFT = nft;
        FLAGS = flags;
        TOKEN_ID = tokenId;
        TOKEN_INDEX = tokenIndex;
    }
    function initialize() external {
        verusToERC20mapping[IADDRESS] = VerusObjects.mappedToken(NFT, FLAGS, TOKEN_INDEX, "MockNFT", TOKEN_ID);
        tokenList.push(IADDRESS);
    }
}

/// @dev TEST ONLY. Exposes VerusBlockProof.validate. Never deploy to production.
contract MockBlockProofHarness {
    function validate(VerusObjects.CPtransactionproof memory p, uint32 exportStart) external pure {
        VerusBlockProof.validate(p, exportStart);
    }
}
