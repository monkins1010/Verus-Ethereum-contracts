// SPDX-License-Identifier: MIT
pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Storage/StorageMaster.sol";
import "../VerusBridge/DaiCustody.sol";

/// @dev TEST ONLY. Pot that keeps shares per holder and credits Vat DAI on exit, as the real one does.
contract MockLivePot {
    mapping(address => uint256) public pie;
    mapping(address => uint256) public vatDai;  // 45 decimals
    uint256 public chi;
    uint256 public rho;
    uint256 nextChi;

    function set(address holder, uint256 shares, uint256 chiNow, uint256 chiAfterDrip) external {
        pie[holder] = shares;
        chi = chiNow;
        nextChi = chiAfterDrip;
        rho = block.timestamp - 1;
    }

    function drip() external returns (uint256) {
        chi = nextChi;
        rho = block.timestamp;
        return chi;
    }

    function exit(uint256 shares) external {
        pie[msg.sender] -= shares;
        vatDai[msg.sender] += chi * shares;
    }

    function take(address from, uint256 rad) external {
        vatDai[from] -= rad;
    }
}

/// @dev TEST ONLY. DaiJoin that pays out tokens it holds against the caller's Vat DAI in MockLivePot.
contract MockLiveDaiJoin {
    MockLivePot immutable POT;
    Token immutable DAI;

    constructor(MockLivePot pot, Token dai) {
        POT = pot;
        DAI = dai;
    }

    function exit(address to, uint256 wad) external {
        POT.take(msg.sender, wad * 10 ** 27);
        require(DAI.transfer(to, wad));
    }
}

/// @dev TEST ONLY. Runs DaiCustody against its own storage. Never deploy to production.
contract MockDaiCustody is VerusStorage {
    function addToken(address currency, address erc20, uint8 flags, uint256 ledger) external {
        verusToERC20mapping[currency] = VerusObjects.mappedToken(erc20, flags, ledger, "", 0);
        tokenList.push(currency);
    }

    function withdrawAbove(address pot, address daiJoin, address recipient, uint256 retained)
        external returns (uint256, uint256)
    {
        return DaiCustody.withdrawAbove(pot, daiJoin, recipient, retained);
    }

    function aliasLedger(address canonical) external view returns (uint256) {
        return DaiCustody.aliasLedger(verusToERC20mapping, tokenList, canonical);
    }
}
