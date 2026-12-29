// SPDX-License-Identifier: MIT
// Bridge between ethereum and verus

pragma solidity >=0.8.9;
pragma abicoder v2;

import "../Libraries/VerusConstants.sol";
import "../Libraries/VerusObjectsNotarization.sol";
import "./NotarizationSerializer.sol";
import "../MMR/VerusBlake2b.sol";
import "../VerusBridge/CreateExports.sol";
import "../VerusBridge/UpgradeManager.sol";
import "../Storage/StorageMaster.sol";
import "../VerusBridge/SubmitImports.sol";
import "../Libraries/VersionedKey.sol";

contract VerusNotarizer is VerusStorage {

    address immutable VETH;
    address immutable BRIDGE;
    address immutable VERUS;

    constructor(address vETH, address Bridge, address Verus){

        VETH = vETH;
        BRIDGE = Bridge;
        VERUS = Verus;
    }

    //reset to empty 9-July-26
    function initialize() external {}

    uint8 constant FORKS_DATA_OFFSET_FOR_HEIGHT = 224;

    uint32 constant FORKS_DATA_CONFIRMED_PROPOSER = 96;
    uint32 constant PROOF_HEIGHT_LOCATION = 68 - 32;  //NOTE: removed blockhash from proofroot, so this is now 68 bytes minus 32 bytes for the blockhash
    uint32 constant LENGTH_OF_FORK_DATA = 96;
    uint constant FORKS_PROPOSER_SLOT = 2;

    // notarization vdxf key
    bytes22 constant vdxfcodePlusVersion = bytes22(0x01367Eaadd291E1976ABc446A143f83c2D4D2C5a8401);
    // upgrade vote carried by a pending notarization, cast only once that notarization is confirmed
    bytes32 constant NOTARIZATION_VOTE_PREFIX = keccak256("notarization.upgrade.vote");
    event NewNotarization (bytes32);
    using VerusBlake2b for bytes;
    
    function currentNotariesLength() public view returns(uint8){

        return uint8(notaries.length);

    }
 
    function setLatestData(bytes calldata serializedNotarization, bytes32 txid, uint32 n, bytes calldata data
        ) external {

        if (claimableFees[VerusConstants.VDXF_DISABLE_CONTRACT_KEY] & VerusConstants.HALT_NOTARIZATIONS != 0) revert("Bridge halted");

        require(!knownNotarizationTxids[txid]);
        knownNotarizationTxids[txid] = true;

        (uint8[] memory _vs,
        bytes32[] memory _rs,
        bytes32[] memory _ss,
        uint32[] memory blockheights,
        address[] memory notaryAddresses) = abi.decode(data,(uint8[],bytes32[], bytes32[],uint32[],address[]));
        require(blockheights.length == notaryAddresses.length);

        bytes32 keccakNotarizationHash;
        bytes32 txidHash;
        
        txidHash = keccak256(abi.encodePacked(txid, serializeUint32(n)));

        keccakNotarizationHash = keccak256(serializedNotarization);

        uint i;
        bytes memory tempBytes;

        tempBytes =  abi.encodePacked(
                    vdxfcodePlusVersion,
                    txidHash,
                    VERUS,
                    serializeUint32(blockheights[i]),
                    notaryAddresses[i], 
                    keccakNotarizationHash);

        for(; i < notaryAddresses.length; i++)
        {
            if (i < (notaryAddresses.length - 1)) {
                checkunique(notaryAddresses, i);
            }
            
            bytes32 hashedNotarizationByID;
            // hash the notarizations with the vdxf key, system, height & NotaryID. the address is masked in 98 bytes in .
            assembly {
                // Update serialized blockheight for this notary (data bytes 74-77, at bits [31:0] of word at offset 78).
                // serializeUint32 byte-swap performed inline: reverses 4 bytes of blockheights[i].
                let bh := mload(add(blockheights, mul(add(i, 1), 32)))
                let sbh := or(or(shl(24, and(bh, 0xFF)), shl(8, and(bh, 0xFF00))), or(shr(8, and(bh, 0xFF0000)), shr(24, and(bh, 0xFF000000))))
                mstore(add(tempBytes, 78), or(and(mload(add(tempBytes, 78)), not(0xFFFFFFFF)), sbh))
                // Update notary address for this iteration (the existing mask preserves VERUS-tail + updated blockheights).
                mstore(add(tempBytes, 98), or(and(mload(add(tempBytes, 98)), shl(160, 0xffffffffffffffffffffffff)), mload(add(notaryAddresses, mul(add(i,1), 32)))))
                
                hashedNotarizationByID := keccak256(add(tempBytes, 0x20), mload(tempBytes))
            }

           // hashedNotarizationByID = keccak256(tempBytes);
            {

                address notaryMainAddress = notaryAddressMapping[notaryAddresses[i]].main;
                require(notaryMainAddress != address(0));

                if (ecrecover(hashedNotarizationByID, _vs[i]-4, _rs[i], _ss[i]) != notaryMainAddress)
                {
                    revert();  
                }
                if (notaryAddressMapping[notaryAddresses[i]].state != VerusConstants.NOTARY_VALID)
                {
                    revert(); 
                }
            }
        }

        if(i < ((notaries.length >> 1) + 1 ))
        {
            revert();
        }

        checkNotarization(serializedNotarization, txid, uint64(n));
    }

    function checkNotarization(bytes calldata serializedNotarization, bytes32 txid, uint64 voutAndHeight ) private {
    
        bytes32 blakeNotarizationHash;

        blakeNotarizationHash = serializedNotarization.createHash();

        address notarizationSerializerAddress = contracts[uint(VerusConstants.ContractType.NotarizationSerializer)];

        (bool success, bytes memory returnBytes) = notarizationSerializerAddress.delegatecall(abi.encodeWithSignature("deserializeNotarization(bytes)", serializedNotarization));
        require(success);

        (bytes32 launchedAndProposer, bytes32 prevnotarizationtxid, bytes32 hashprevnotarization, bytes32 stateRoot, 
                uint32 verusProofheight, address votetxid, uint256 reserves) = abi.decode(returnBytes, (bytes32, bytes32, bytes32, bytes32, uint32, address, uint256));

        // Hold the vote until this notarization is confirmed, so votes on forks that are later pruned are never counted.
        if (votetxid != address(0)) {
            storageGlobal[keccak256(abi.encodePacked(NOTARIZATION_VOTE_PREFIX, blakeNotarizationHash))] = abi.encode(votetxid);
        }

        if( reserves != 0) {
            claimableFees[bytes32(uint256(uint160(VerusConstants.VDXF_ETH_DAI_VRSC_LAST_RESERVES)))] = reserves;
        }

        voutAndHeight |= uint64(verusProofheight) << 32; // pack two 32bit numbers into one uint64
        launchedAndProposer |= bytes32(uint256(voutAndHeight) << VerusConstants.NOTARIZATION_VOUT_NUM_INDEX); // Also pack in the voutnum at the end of the uint256

        setNotarizationProofRoot(blakeNotarizationHash, hashprevnotarization, txid, prevnotarizationtxid, launchedAndProposer, stateRoot);

        // If the bridge is active and VRSC remaining has not been sent
        if (remainingLaunchFeeReserves != 0 && bridgeConverterActive) { 

            if (remainingLaunchFeeReserves > (VerusConstants.verusTransactionFee * 2)) {
                bool success2; bytes memory retData;
                (success2, retData) = contracts[uint(VerusConstants.ContractType.SubmitImports)].delegatecall(abi.encodeWithSelector(SubmitImports.sendBurnBackToVerus.selector, 0, VERUS, 0));
                require(success2);
                (VerusObjects.CReserveTransfer memory LPtransfer,) = abi.decode(retData, (VerusObjects.CReserveTransfer, bool)); 

                uint256 previousFlow = InternalCall.enter(claimableFees, InternalCall.NOTARIZE);
                (success2, retData) = contracts[uint(VerusConstants.ContractType.CreateExport)].delegatecall(abi.encodeWithSelector(CreateExports.externalCreateExportCallPayable.selector, abi.encode(LPtransfer, true)));
                require(success2);
                InternalCall.exit(claimableFees, previousFlow);
                remainingLaunchFeeReserves = 0;
            }
        }
        emit NewNotarization(blakeNotarizationHash);
    }

    function castVote(address votetxid) private {

        // If the vote is address(0) and the vote has not started, or the vote hash has already been used, return
        if ((votetxid == address(0) && rollingVoteIndex == VerusConstants.DEFAULT_INDEX_VALUE)
                || successfulVoteHashes[votetxid] == VerusConstants.MAX_UINT256) {
            return;
        }

        // if the vote hash has not been used, save the vote start timestamp
        if(votetxid != address(0) && successfulVoteHashes[votetxid] == 0) {
            successfulVoteHashes[votetxid] = block.timestamp;
        } else if (votetxid != address(0) && (block.timestamp - successfulVoteHashes[votetxid]) > (VerusConstants.SECONDS_IN_DAY * 20)) {
            // if 20 days have passed since the vote started, set the vote hash as used
            successfulVoteHashes[votetxid] = VerusConstants.MAX_UINT256;

            // clear only the expired hash's votes, other packages keep theirs.
            clearVotesFor(votetxid);
            return;
        }
        
        if(rollingVoteIndex >= (VerusConstants.VOTE_LENGTH - 1)) {
            rollingVoteIndex = 0;
        } else {
            rollingVoteIndex = rollingVoteIndex + 1;
        }

        // save an empty global write if the value to be written is the same as the current value
        if (votetxid != rollingUpgradeVotes[rollingVoteIndex]) {
            rollingUpgradeVotes[rollingVoteIndex] = votetxid;
        }

    }

    function castConfirmedVote(bytes32 hashOfNotarization) private {

        bytes32 voteKey = keccak256(abi.encodePacked(NOTARIZATION_VOTE_PREFIX, hashOfNotarization));
        bytes memory vote = storageGlobal[voteKey];

        // A notarization without a vote still rolls the window, so votes that are no longer given age out.
        if (vote.length == 0) {
            castVote(address(0));
            return;
        }

        delete storageGlobal[voteKey];
        castVote(abi.decode(vote, (address)));
    }

    function clearVotesFor(address votetxid) private {

        for (uint i = 0; i < VerusConstants.VOTE_LENGTH; i++)
        {
            if (rollingUpgradeVotes[i] == votetxid) {
                rollingUpgradeVotes[i] = address(0);
            }
        }
    }

    function decodeNotarization(uint index) public view returns (VerusObjectsNotarization.NotarizationForks[] memory)
        {
            uint32 nextOffset;

            bytes storage tempArray = bestForks[index];

            bytes32 hashOfNotarization;
            bytes32 txid;
            bytes32 packedPositions;
            bytes32 slotHash;
            VerusObjectsNotarization.NotarizationForks[] memory retval = new VerusObjectsNotarization.NotarizationForks[]((tempArray.length / LENGTH_OF_FORK_DATA) + 1);
            if (tempArray.length > 1)
            {
                bytes32 slot;
                assembly {
                            mstore(add(slot, 32),tempArray.slot)
                            slotHash := keccak256(add(slot, 32), 32)
                         }

                for (int i = 0; i < int(tempArray.length / LENGTH_OF_FORK_DATA); i++) 
                {
                    assembly {
                        hashOfNotarization := sload(add(slotHash,nextOffset))
                        nextOffset := add(nextOffset, 1)  
                        txid := sload(add(slotHash,nextOffset))

                        nextOffset := add(nextOffset, 1) 
                        packedPositions :=sload(add(slotHash,nextOffset))
                        nextOffset := add(nextOffset, 1)
                    }

                    retval[uint(i)] =  VerusObjectsNotarization.NotarizationForks(hashOfNotarization, txid, packedPositions);
                }
            }
            return retval;
        }

    function encodeNotarization(uint index, VerusObjectsNotarization.NotarizationForks memory notarizations)private  {

        if (bestForks.length < index + 1)
        {
            bestForks.push("");  //initialize empty bytes array
        }

        bestForks[index] = abi.encodePacked(bestForks[index], notarizations.hashOfNotarization, 
                                            notarizations.txid,
                                            notarizations.proposerPacked);
    }

    function encodeStandardNotarization(VerusObjectsNotarization.NotarizationForks memory firstNotarization, bytes memory secondNotarization)private  {
        
        bestForks[0] = abi.encodePacked(firstNotarization.hashOfNotarization, 
                                            firstNotarization.txid,
                                            firstNotarization.proposerPacked,
                                            secondNotarization);

    }

    function getHighestPendingHeight() private view returns (uint32 highestHeight)
    {
        for (uint i = 0; i < bestForks.length; i++)
        {
            bytes storage tempArray = bestForks[i];
            uint entries = tempArray.length / LENGTH_OF_FORK_DATA;
            bytes32 slotHash;
            bytes32 slot;
            assembly {
                mstore(add(slot, 32), tempArray.slot)
                slotHash := keccak256(add(slot, 32), 32)
            }
            // Skip entry 0 (the confirmed notarization), each entry is 3 slots: hash, txid, proposer.
            for (uint j = 1; j < entries; j++)
            {
                uint32 height;
                assembly {
                    height := shr(FORKS_DATA_OFFSET_FOR_HEIGHT, sload(add(slotHash, add(mul(j, 3), FORKS_PROPOSER_SLOT))))
                }
                if (height > highestHeight)
                {
                    highestHeight = height;
                }
            }
        }
    }

    function setNotarizationProofRoot(bytes32 hashedNotarization,
            bytes32 hashprevnotarization, bytes32 txidHash, bytes32 hashprevtxid, bytes32 proposer, bytes32 stateRoot) private 
    {
        int forkIdx = -1;
        int forkPos;

        // Incoming notarization height must be greater than the highest pending notarization height in any fork
        // (bestForks[i][1] onwards), so a same height notarization cannot overwrite an existing proofs[] entry.
        if (uint32(uint256(proposer >> FORKS_DATA_OFFSET_FOR_HEIGHT)) <= getHighestPendingHeight())
        {
            revert("notarization height not above pending");
        }

        VerusObjectsNotarization.NotarizationForks[] memory notarizations;   
        for (int i = 0; i < int(bestForks.length) ; i++) 
        {
            notarizations =  decodeNotarization(uint(i));
            // Notarization length is always +1 more than the amount we have, as slot is ready to be filled.
            for (int j = int(notarizations.length) - 2; j >= 0; j--)
            {
                if (hashprevnotarization == notarizations[uint(j)].hashOfNotarization ||
                        hashprevtxid == notarizations[uint(j)].txid)
                {
                    forkIdx = i;
                    forkPos = j;
                    break;
                }
            }
            if (forkIdx > -1)
            {
                break;
            }
        }

        if (forkIdx == -1 && bestForks.length != 0)
        {
            revert();
        }

        if (forkIdx == -1){
            forkIdx = 0;
        }
        
        if (forkPos != int(notarizations.length) - 2 && bestForks.length != 0)  
        {
            forkIdx = int(bestForks.length);
            encodeNotarization(uint(forkIdx), notarizations[uint(0)]);
        }

        // If the position that is matched is the second stored one, then that becomes the new confirmed.
        if(forkPos == 1)
        {
            if (bestForks.length > 1)
            {
                delete bestForks;
                bestForks.push("");
            }
            
            //pack vout in at the end of the proposer 22 bytes ctransferdest
            encodeStandardNotarization(notarizations[1], abi.encode(hashedNotarization, 
                txidHash, proposer));

            castConfirmedVote(notarizations[1].hashOfNotarization);

            // The proofs are indexed by height, the height is stored in the proposers last 32 bits. Stored ine the proof is stateroot and the previous proof height.

            proofs[bytes32(uint256(uint32(uint256(proposer >> FORKS_DATA_OFFSET_FOR_HEIGHT))))] = abi.encodePacked(stateRoot, uint32(uint256(notarizations[1].proposerPacked) >> FORKS_DATA_OFFSET_FOR_HEIGHT));

            // Set bridge launched if confirmed notarization contains Bridge Launched bit packed on the end of proposer

            if (!bridgeConverterActive && ((uint256(notarizations[1].proposerPacked) >> VerusConstants.UINT176_BITS_SIZE) & 0xff) == 1) {
                    bridgeConverterActive = true;
            }
        }
        else
        {
            encodeNotarization(uint(forkIdx), VerusObjectsNotarization.NotarizationForks(hashedNotarization,
                txidHash, proposer));
            // Write proofs entry so that if this notarization later becomes confirmed via fork resolution,
            // getLastConfirmedVRSCStateRoot() can find its stateRoot. Without this, a fork resolution sets
            // bestForks[0] slot 2 to this notarization's height, but proofs[height] would be empty.
            // Guard: notarizations is only populated when bestForks was non-empty (i.e. a previous
            // notarization existed). On the very first call bestForks is empty and notarizations has
            // length 0, so accessing notarizations[forkPos] would panic with array out-of-bounds.
            if (notarizations.length > 0) {
                proofs[bytes32(uint256(uint32(uint256(proposer >> FORKS_DATA_OFFSET_FOR_HEIGHT))))] = abi.encodePacked(stateRoot, uint32(uint256(notarizations[uint(forkPos)].proposerPacked) >> FORKS_DATA_OFFSET_FOR_HEIGHT));
            }
        }
    }

    function checkunique(address[] memory ids, uint i) private pure
    {
        for (uint j = i + 1; j < ids.length; j++)
        {
            if (ids[i] == ids[j])
                revert();
        }
    }

    function getProofCosts(uint256 proofOption) external pure returns (uint256) {
        uint256[3] memory feePrices = [uint256(0.01 ether),uint256(0.005 ether),uint256(0.0025 ether)];
        return feePrices[proofOption];
    }

    //users can pass in 0,1,2 to get the latest confirmed / priorconfirmed  / second prior confirmed stateroot.
    //otherwise if they enter a height the proof is free.
    // returned value is uint32 height, bytes32 stateroot and uint32 previous height serialized together (big-endian).
    // if an explicit height has no stored proof only the uint32 height is returned.
    function getProof(uint256 proofHeightOptions) public payable returns (bytes memory) {

        uint256 feePrice;
        uint256 feeShare;
        uint256 remainder;

        // Price for proofs being returned.
        uint256[3] memory feePrices = [uint256(0.01 ether),uint256(0.005 ether),uint256(0.0025 ether)];

        uint256 proposerAndHeight;
        bytes memory tempBytes = bestForks[0];

        verusToERC20mapping[VETH].tokenIndex += msg.value / VerusConstants.SATS_TO_WEI_STD;

        assembly {
            proposerAndHeight := mload(add(tempBytes, FORKS_DATA_CONFIRMED_PROPOSER))
        } 
        
        if (proofHeightOptions < 3) {
            feePrice = feePrices[proofHeightOptions];
            feeShare = (msg.value / VerusConstants.SATS_TO_WEI_STD) / 2;
            remainder = (msg.value / VerusConstants.SATS_TO_WEI_STD) % 2;
        
            require(msg.value == feePrice, "Not enough fee");

            // Proposer and notaries get share of fees
            // any remainder from divide by 2 or equal share to the notaries gets added to proposers share.
            // The proposer is credited only when sendfees can pay its key (a 20-byte PKH or ID, as for the
            // exporters in Imports.setExporterFees); any other key's share goes to the notary pool.
            claimableFees[VerusConstants.VDXF_SYSTEM_NOTARIZATION_NOTARYFEEPOOL] += feeShare;
            uint176 proposer = uint176(proposerAndHeight);
            uint16 proposerTypeAndLength = uint16(proposer >> VerusConstants.UINT160_BITS_SIZE);
            if ((proposerTypeAndLength == ((uint16(VerusConstants.DEST_PKH) << 8) | 20) ||
                 proposerTypeAndLength == ((uint16(VerusConstants.DEST_ID) << 8) | 20)) && uint160(proposer) != 0) {
                setClaimedFees(bytes32(uint256(proposer)), (feeShare + remainder));
            } else {
                claimableFees[VerusConstants.VDXF_SYSTEM_NOTARIZATION_NOTARYFEEPOOL] += feeShare + remainder;
            }
        }

        if (proofHeightOptions == 0) {
            // if the most recent confirmed is requested just get the height from the bestforks
            return abi.encodePacked(uint32(proposerAndHeight >> FORKS_DATA_OFFSET_FOR_HEIGHT), proofs[(bytes32(proposerAndHeight >> FORKS_DATA_OFFSET_FOR_HEIGHT))]);

        } else if(proofHeightOptions == 1 || proofHeightOptions == 2) {

            // if the prior confirmed or second prior confirmed notarization is required extract the height from the newest confirmed.

            tempBytes = proofs[(bytes32(proposerAndHeight >> FORKS_DATA_OFFSET_FOR_HEIGHT))];
            uint32 previousConfirmedHeight;

            assembly {
                previousConfirmedHeight := mload(add(tempBytes, PROOF_HEIGHT_LOCATION))
            } 

            if(proofHeightOptions == 1) {
                return abi.encodePacked(uint32(previousConfirmedHeight), proofs[bytes32(uint256(previousConfirmedHeight))]);
            }

            tempBytes = proofs[bytes32(uint256(previousConfirmedHeight))];

            uint32 secondPreviousConfirmedHeight;
            assembly {
                secondPreviousConfirmedHeight := mload(add(tempBytes, PROOF_HEIGHT_LOCATION))
            } 

            return abi.encodePacked(uint32(secondPreviousConfirmedHeight), proofs[bytes32(uint256(secondPreviousConfirmedHeight))]);

        } else {

           return abi.encodePacked(uint32(proofHeightOptions), proofs[bytes32(proofHeightOptions)]);
        }
    }

    function setClaimedFees(bytes32 _address, uint256 fees) private
    {
        VersionedKey.credit(claimableFees, _address, fees);
    }

    function serializeUint32(uint32 number) public pure returns(uint32){
        // swap bytes
        number = ((number & 0xFF00FF00) >> 8) | ((number & 0x00FF00FF) << 8);
        number = (number >> 16) | (number << 16);
        return number;
    }


}
