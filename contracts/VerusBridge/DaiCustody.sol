// SPDX-License-Identifier: MIT
// Bridge between ethereum and verus

pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusObjects.sol";
import "../Libraries/VerusConstants.sol";
import "./dsrinterface.sol";

library DaiCustody {

    uint256 constant RAY = 10 ** 27;

    /// @dev Leaves enough DSR shares to cover `retained` wei of DAI and sends the DAI of all the others, interest
    ///      included, to `recipient`. Takes the share count from the Pot, not from VDXFID_DAI_DSR_SUPPLY, so any drift
    ///      in that is not carried over. The shares kept are rounded up, so they are worth at least `retained`.
    ///      Reverts if the DSR holds less than `retained` or if any step fails.
    function withdrawAbove(address pot, address daiJoin, address recipient, uint256 retained)
        internal returns (uint256 amount, uint256 sharesKept)
    {
        uint256 chi = (block.timestamp > PotLike(pot).rho()) ? PotLike(pot).drip() : PotLike(pot).chi();
        sharesKept = (retained * RAY + chi - 1) / chi;
        uint256 shares = PotLike(pot).pie(address(this));
        require(shares >= sharesKept, "DSR below DAI ledger");
        shares -= sharesKept;
        amount = chi * shares / RAY;
        PotLike(pot).exit(shares);
        JoinLike(daiJoin).exit(recipient, amount);
    }

    /// @dev Custody held under every other currency that maps the same ERC-20 as `canonical`, in Verus 8-decimal
    ///      units. Verus allows several currencies to map one ERC-20, and all DAI deposits share one DSR position, so
    ///      each of these ledgers is a claim on it. A currency listed twice in tokenList is counted once.
    function aliasLedger(
        mapping(address => VerusObjects.mappedToken) storage ledgers,
        address[] storage tokens,
        address canonical
    ) internal view returns (uint256 total) {
        address erc20 = ledgers[canonical].erc20ContractAddress;
        uint256 length = tokens.length;
        for (uint i = 0; i < length; i++) {
            address currency = tokens[i];
            VerusObjects.mappedToken storage token = ledgers[currency];
            if (currency == canonical || token.erc20ContractAddress != erc20 ||
                    token.flags & VerusConstants.MAPPING_ETHEREUM_OWNED == 0) continue;
            uint256 j;
            while (tokens[j] != currency) j++;
            if (j == i) total += token.tokenIndex;
        }
    }
}
