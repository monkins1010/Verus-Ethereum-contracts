// SPDX-License-Identifier: MIT
// Bridge between ethereum and verus
pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusObjects.sol";
import "../Libraries/InternalCall.sol";
import "../Libraries/VerusObjectsCommon.sol";
import "../Libraries/VerusConstants.sol";
import "../Storage/StorageMaster.sol";
import "./VerusCrossChainExport.sol";

contract ExportManager is VerusStorage  {

    address immutable VETH;
    address immutable BRIDGE;
    address immutable VERUS;
    address immutable DAIERC20ADDRESS;   // added for token payout functions moved from TokenManager

    // ── Token payout constants (selectors hardcoded to avoid Token/IERC721/IERC1155 imports) ──
    uint8 constant SEND_FAILED            = 1;
    uint8 constant SEND_SUCCESS           = 2;
    uint8 constant SEND_SUCCESS_ERC1155   = 3;
    uint8 constant SEND_SUCCESS_ERC721    = 4;
    uint8 constant SEND_SUCCESS_ERC20_MINTED = 5;
    uint8 constant SEND_SUCCESS_ETH       = 6;
    bytes4 constant ERC20_SEND_SELECTOR   = bytes4(0xa9059cbb); // ERC20.transfer(address,uint256)
    bytes4 constant ERC20_MINT_SELECTOR   = bytes4(0x40c10f19); // Token.mint(address,uint256)
    bytes4 constant ERC721_SEND_SELECTOR  = bytes4(0x23b872dd); // IERC721.transferFrom(address,address,uint256)
    bytes4 constant ERC1155_SEND_SELECTOR = bytes4(0xf242432a); // IERC1155.safeTransferFrom(address,address,uint256,uint256,bytes)

    constructor(address vETH, address Bridge, address Verus, address daiERC20Address){

        VETH             = vETH;
        BRIDGE           = Bridge;
        VERUS            = Verus;
        DAIERC20ADDRESS  = daiERC20Address;
    }

    //reset to empty 9-July-26
    function initialize() external {}

    uint8 constant UINT160_SIZE = 20; 
    uint8 constant FEE_OFFSET = 20 + 20 + 20 + 8; // 3 x 20bytes address + 64bit uint // 3 x 20bytes address + 64bit uint
    // Aux dest can only be one vector, of one vector which is a CTransferDestiantion of an R address.
    uint8 constant AUX_DEST_LENGTH = 24;
    uint256 constant RESTITUTION_SEND_GAS = 50000;

    function ERC20Registered(address _iaddress) private view returns (bool) {

        return verusToERC20mapping[_iaddress].flags > 0;
        
    }

    /// @notice Validates a transfer and its payment, and sends the restitution share of the send fee.
    /// @return fees What the transfer must carry to Verus as its fee, or 0 when it is refused. The caller must export
    ///         this instead of transfer.fees, which still includes the share sent to restitution.
    function checkExport(VerusObjects.CReserveTransfer memory transfer) external payable returns (uint256 fees){

        InternalCall.only(claimableFees, InternalCall.SEND_TRANSFER);
       
        uint256 requiredFees = VerusConstants.transactionFee;  //0.003 eth in WEI (To vrsc) NOTE: convert to VRSC from ETH.
        int64 bounceBackFee;
        int64 transferFee;
        bytes memory serializedDest;
        address gatewayID;
        address gatewayCode;
        address destAddressID;

        require (checkTransferFlags(transfer), "Flag Check failed"); 
 
        serializedDest = transfer.destination.destinationaddress;  
        assembly 
        {
            destAddressID := mload(add(serializedDest, UINT160_SIZE))
        }

        if (verusToERC20mapping[transfer.currencyvalue.currency].flags & (VerusConstants.MAPPING_ERC721_NFT_DEFINITION 
            | VerusConstants.MAPPING_ERC1155_NFT_DEFINITION | VerusConstants.MAPPING_ERC1155_ERC_DEFINITION) != 0) 
        {
            require (transfer.flags == VerusConstants.VALID, "Invalid flags for NFT transfer");
            require (transfer.currencyvalue.amount == 1 
                     || verusToERC20mapping[transfer.currencyvalue.currency].flags & VerusConstants.MAPPING_ERC1155_ERC_DEFINITION 
                     == VerusConstants.MAPPING_ERC1155_ERC_DEFINITION, "Currency value must be 1 Satoshi");
            require (serializedDest.length == VerusConstants.UINT160_SIZE, "destination address not 20 bytes");
        }

        // Check destination address is not zero
        require (destAddressID != address(0), "Destination Address null");
        require (transfer.currencyvalue.currency != transfer.secondreserveid, "Cannot convert like for like");

        if (!bridgeConverterActive) {

            require (transfer.feecurrencyid == VERUS, "feecurrencyid != vrsc");
            
            if (transfer.destination.destinationtype == (VerusConstants.DEST_ETH + VerusConstants.FLAG_DEST_GATEWAY + VerusConstants.FLAG_DEST_AUX) ||
                transfer.flags != VerusConstants.VALID)
                return 0;

            require (transfer.destination.destinationaddress.length == VerusConstants.UINT160_SIZE, "destination address not 20 bytes");

        } else {
            
            require(transfer.fees <= uint64(type(int64).max), "fee too large");
            transferFee = int64(transfer.fees);

            require(transfer.feecurrencyid == VETH, "Fee Currency not vETH"); //TODO:Accept more fee currencies

            if (transfer.destination.destinationtype == (VerusConstants.FLAG_DEST_GATEWAY + VerusConstants.DEST_ETH + VerusConstants.FLAG_DEST_AUX)) {

                // destinationaddress is concatenated with the gateway back address (bridge.veth) + (gatewayCode) + 0.003 ETH in fees uint64LE
                // destinationaddress is also concatenated with aux dest 
                assembly 
                {
                    gatewayID := mload(add(serializedDest, 40)) // second 20bytes in bytes array
                    gatewayCode := mload(add(serializedDest, 60)) // third 20bytes in bytes array
                    bounceBackFee := mload(add(serializedDest, FEE_OFFSET))
                }

                require (transfer.destination.destinationaddress.length == (FEE_OFFSET + AUX_DEST_LENGTH), "destination address not 68 + 24 bytes");    
                uint32 auxDestPrefix;
                address auxDestAddress;
                
                assembly 
                {
                    auxDestPrefix := mload(add(add(serializedDest, FEE_OFFSET), 4)) // 4bytes AUX_DEST_PREFIX_CONSTANT
                    auxDestAddress := mload(add(add(serializedDest, FEE_OFFSET), 24)) // destaddress
                }
                
                require (auxDestPrefix == VerusConstants.AUX_DEST_PREFIX, "auxDestPrefix Incorrect");
                require (auxDestAddress != address(0), "auxDestAddress must not be empty");
                require (gatewayID == VETH, "GatewayID not VETH");
                require (gatewayCode == address(0), "GatewayCODE must be empty");

                bounceBackFee = reverse(uint64(bounceBackFee));
                //TODO: Change bounce back fee to be the calculated fee.
                require (bounceBackFee >= int64(VerusConstants.verusvETHReturnFee), "Return fee not >= 0.01ETH");

                transferFee += bounceBackFee;
                requiredFees += convertFromVerusNumber(uint64(bounceBackFee),18);  //bounceback fees required as well as send fees

            } else if (transfer.destination.destinationtype == VerusConstants.DEST_PKH ||
                       transfer.destination.destinationtype == VerusConstants.DEST_ID) {
                require(transfer.destination.destinationaddress.length == VerusConstants.UINT160_SIZE,
                        "destination address not 20 bytes");
            } else {
                return 0;
            }

        }

        // Check fees are included in the ETH value if sending ETH, or are equal to the fee value for tokens.
        uint amount;
        amount = transfer.currencyvalue.amount;

        if (bridgeConverterActive)
        { 
            if (convertFromVerusNumber(uint64(transferFee), 18) < requiredFees)
            {
                revert ("ETH Fees to Low");
            }            
            else if (transfer.currencyvalue.currency == VETH && 
                msg.value < convertFromVerusNumber(uint256(amount + uint64(transferFee)), 18))
            {
                revert ("ETH sent < (amount + fees)");
            } 
            else if (transfer.currencyvalue.currency != VETH &&
                    msg.value < convertFromVerusNumber(uint64(transferFee), 18))
            {
                revert ("ETH fee sent < fees for token");
            } 

            // transfer.fees is at least the send fee here: transferFee covers it on top of the bounce back fee.
            fees = transfer.fees - _sendRestitutionShare();
        }
        else 
        {
            if (transfer.fees != VerusConstants.verusTransactionFee)
            {
                revert ("Invalid VRSC fee");
            }
            else if (transfer.currencyvalue.currency == VETH &&
                     (convertFromVerusNumber(amount, 18) + requiredFees) != msg.value)
            {
                revert ("ETH Fee to low");
            }
            else if(transfer.currencyvalue.currency != VETH && requiredFees != msg.value)
            {
                revert ("ETH Fee to low (token)");
            }
            // Before launch the Verus side is paid in VRSC, and the ETH fee goes to the notary pool.
            claimableFees[VerusConstants.VDXF_SYSTEM_NOTARIZATION_NOTARYFEEPOOL]  += VerusConstants.verusvETHTransactionFee;
            fees = transfer.fees;
        } 
    }

    /// @dev Sends SEND_FEE_RESTITUTION to the restitution token and returns the amount sent. Returns 0 once restitution
    ///      is complete, or if the send fails: that share then goes to Verus with the rest of the fee, so a transfer
    ///      never depends on the recipient. The caller has already counted msg.value in the vETH ledger.
    function _sendRestitutionShare() private returns (uint64) {
        if (claimableFees[VerusConstants.RESTITUTION_COMPLETE_KEY] != 0) return 0;
        (bool success, ) = payable(VerusConstants.VERUS_USAGE_CONTRACT).call{
            value: VerusConstants.SEND_FEE_RESTITUTION * VerusConstants.SATS_TO_WEI_STD, gas: RESTITUTION_SEND_GAS}("");
        if (!success) return 0;
        verusToERC20mapping[VETH].tokenIndex -= VerusConstants.SEND_FEE_RESTITUTION;
        return VerusConstants.SEND_FEE_RESTITUTION;
    }

    function checkTransferFlags(VerusObjects.CReserveTransfer memory transfer) public view returns(bool) {

        require(transfer.destsystemid == address(0), "currencycheckfailed");

        if (transfer.version != VerusConstants.CURRENT_VERSION || 
            (transfer.flags & (VerusConstants.INVALID_FLAGS | VerusConstants.VALID) ) != VerusConstants.VALID)
        {
            revert ("Invalid Flag used");
        }

        VerusObjects.mappedToken memory sendingCurrency = verusToERC20mapping[transfer.currencyvalue.currency];
        VerusObjects.mappedToken memory destinationCurrency = verusToERC20mapping[transfer.destcurrencyid];

        if (!(transfer.destination.destinationtype == (VerusConstants.DEST_ETH + VerusConstants.FLAG_DEST_GATEWAY + VerusConstants.FLAG_DEST_AUX) || 
                transfer.destination.destinationtype == VerusConstants.DEST_ID ||
                transfer.destination.destinationtype == VerusConstants.DEST_PKH) ||
                sendingCurrency.flags == 0)
        {
            revert ("Invalid desttype");
        }

        if (transfer.flags == VerusConstants.VALID && transfer.secondreserveid == address(0))
        {
            require ((transfer.destcurrencyid == (bridgeConverterActive ? BRIDGE : VERUS) && 
                     (transfer.destination.destinationtype == VerusConstants.DEST_ID ||
                      transfer.destination.destinationtype == VerusConstants.DEST_PKH)),  
                        "Invalid desttype");
        }
        else if (transfer.flags == (VerusConstants.VALID + VerusConstants.CONVERT + VerusConstants.RESERVE_TO_RESERVE))
        {
            require(sendingCurrency.flags & VerusConstants.MAPPING_PARTOF_BRIDGEVETH == VerusConstants.MAPPING_PARTOF_BRIDGEVETH &&
                    destinationCurrency.flags & VerusConstants.MAPPING_ISBRIDGE_CURRENCY == VerusConstants.MAPPING_ISBRIDGE_CURRENCY &&
                    verusToERC20mapping[transfer.secondreserveid].flags & VerusConstants.MAPPING_PARTOF_BRIDGEVETH == VerusConstants.MAPPING_PARTOF_BRIDGEVETH,
                        "Cannot convert non bridge reserves");
        }
        else if (transfer.flags == (VerusConstants.VALID + VerusConstants.CONVERT + VerusConstants.IMPORT_TO_SOURCE))
        {
            require(sendingCurrency.flags & VerusConstants.MAPPING_ISBRIDGE_CURRENCY == VerusConstants.MAPPING_ISBRIDGE_CURRENCY  &&
                    destinationCurrency.flags & VerusConstants.MAPPING_PARTOF_BRIDGEVETH == VerusConstants.MAPPING_PARTOF_BRIDGEVETH &&
                    transfer.secondreserveid == address(0),
                        "Cannot import non reserve to source");
        }
        else if (transfer.flags == (VerusConstants.VALID + VerusConstants.CONVERT))
        {
            require(sendingCurrency.flags & VerusConstants.MAPPING_PARTOF_BRIDGEVETH == VerusConstants.MAPPING_PARTOF_BRIDGEVETH  &&
                    destinationCurrency.flags & VerusConstants.MAPPING_ISBRIDGE_CURRENCY == VerusConstants.MAPPING_ISBRIDGE_CURRENCY &&
                    transfer.secondreserveid == address(0),
                        "Cannot convert non reserve");
        }
        else 
        {
            revert ("Invalid flag combination");
        }

        return true;

    }

    function reverse(uint64 input) public pure returns (int64) 
    {
        // swap bytes
        input = ((input & 0xFF00FF00FF00FF00) >> 8) |
            ((input & 0x00FF00FF00FF00FF) << 8);

        // swap 2-byte long pairs
        input = ((input & 0xFFFF0000FFFF0000) >> 16) |
            ((input & 0x0000FFFF0000FFFF) << 16);

        // swap 4-byte long pairs
        input = (input >> 32) | (input << 32);

        return int64(input);
    }

    function convertFromVerusNumber(uint256 a,uint8 decimals) public pure returns (uint256) {
        uint8 power = 10; //default value for 18
        uint256 c = a;

        if(decimals > 8 ) {
            power = decimals - 8;// number of decimals in verus
            c = a * (10 ** power);
        }else if(decimals < 8){
            power = 8 - decimals;// number of decimals in verus
            c = a / (10 ** power);
        }
      
        return c;
    }

    function getReadyExportsByRange(uint _startBlock, uint _endBlock) external view returns(VerusObjects.CReserveTransferSetCalled[] memory returnedExports){

        uint outputSize;
        uint heights = _startBlock;
        bool loop = cceLastEndHeight > 0;

        if (!loop) return returnedExports;

        while (loop) {
            heights = _readyExports[heights].endHeight + 1;
            if (heights > _endBlock || heights == 1) {
                break;
            }
            outputSize++;
        }

        returnedExports = new VerusObjects.CReserveTransferSetCalled[](outputSize);
        VerusObjects.CReserveTransferSet memory tempSet;
        heights = _startBlock;

        for (uint i = 0; i < outputSize; i++) {
            tempSet = _readyExports[heights];
            returnedExports[i] = VerusObjects.CReserveTransferSetCalled(tempSet.exportHash, tempSet.prevExportHash, uint64(heights), tempSet.endHeight, tempSet.transfers);
            heights = tempSet.endHeight + 1;
        }
        return returnedExports;
    }

    // ════════════════════════════════════════════════════════════════════════
    // TOKEN PAYOUT FUNCTIONS  (moved from TokenManager / Imports.sol)
    // sendCurrencyToETHAddress and recordToken are called via delegatecall
    // from Imports.importTransactions / Imports.launchToken respectively.
    // ════════════════════════════════════════════════════════════════════════
    function sendCurrencyToETHAddress(
        address tokenERCAddress,
        address destinationAddress,
        uint256 sendAmount,
        uint32 selector,
        uint256 TokenId
    ) public returns (uint8) {

        InternalCall.only(claimableFees, InternalCall.EXECUTE_IMPORT | InternalCall.CLAIM_REFUND);
        bytes memory data;
        uint256 amount;
        bool success;

        if (selector == uint32(ERC20_MINT_SELECTOR) || selector == uint32(ERC20_SEND_SELECTOR)) {
            (success, data) = tokenERCAddress.call{gas: 30000}(abi.encodeWithSelector(bytes4(0x313ce567))); // ERC20.decimals()
            if (!success || data.length != 32) return SEND_FAILED;
            uint256 dec = abi.decode(data, (uint256));
            // New deposits are capped at 18 decimals (CreateExports). The payout bound is the overflow-safe one so
            // custody deposited before that cap can still leave; an overflow in convertFromVerusNumber reverts
            // inside this delegatecall and becomes a refund, so it can't revert the import.
            if (dec > 85) return SEND_FAILED;
            amount = convertFromVerusNumber(sendAmount, uint8(dec));
        }

        if (tokenERCAddress == DAIERC20ADDRESS) {
            address ccx = contracts[uint(VerusConstants.ContractType.VerusCrossChainExport)];
            (success,) = ccx.delegatecall(abi.encodeWithSelector(VerusCrossChainExport.exit.selector, destinationAddress, amount));
            return success ? SEND_SUCCESS : SEND_FAILED;
        } else if (selector == uint32(ERC20_MINT_SELECTOR) || selector == uint32(ERC20_SEND_SELECTOR)) {
            data = abi.encodeWithSelector(bytes4(selector), destinationAddress, amount);
        } else if (selector == uint32(ERC721_SEND_SELECTOR)) {
            data = abi.encodeWithSelector(bytes4(selector), address(this), destinationAddress, TokenId);
        } else if (selector == uint32(ERC1155_SEND_SELECTOR)) {
            data = abi.encodeWithSelector(bytes4(selector), address(this), destinationAddress, TokenId, sendAmount, "");
        }

        (success, data) = tokenERCAddress.call{gas: 100000}(data);
        if (!success) return SEND_FAILED;
        if (data.length != 0 && (data.length != 32 || abi.decode(data, (uint256)) == 0)) return SEND_FAILED;
        return selector == uint32(ERC20_MINT_SELECTOR) ? SEND_SUCCESS_ERC20_MINTED : SEND_SUCCESS;
    }
}