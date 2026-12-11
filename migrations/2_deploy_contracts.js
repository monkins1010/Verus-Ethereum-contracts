const Web3 = require('web3');
const setup = require('./setup.js');
var UpgradeManager = artifacts.require("./VerusBridge/UpgradeManager.sol");
var VerusTokenManager = artifacts.require("./VerusBridge/TokenManager.sol");
var VerusSerializer = artifacts.require("./VerusBridge/VerusSerializer.sol");
var VerusNotarizer = artifacts.require("./VerusNotarizer/VerusNotarizer.sol");
var VerusProof = artifacts.require("./MMR/VerusProof.sol");
var VerusCCE = artifacts.require("./VerusBridge/VerusCrossChainExport.sol");
var CreateExports = artifacts.require("./VerusBridge/CreateExports.sol");
var SubmitImports = artifacts.require("./VerusBridge/SubmitImports.sol");
var PendingImports = artifacts.require("./VerusBridge/PendingImports.sol");
var Imports = artifacts.require("./VerusBridge/Imports.sol");
var NotarizationSerializer = artifacts.require("./VerusNotarizer/NotarizationSerializer.sol");
var VerusNotaryTools = artifacts.require("./VerusNotarizer/NotaryTools.sol");
var ExportManager = artifacts.require("./VerusBridge/ExportManager.sol");
var VerusBlake2b = artifacts.require("./MMR/VerusBlake2b.sol");
var VerusMMR = artifacts.require("./MMR/VerusMMR.sol");
var VerusDelegator = artifacts.require("./Main/Delegator.sol");
var Token = artifacts.require("./VerusBridge/Token.sol");
var MockDaiJoin = artifacts.require("MockDaiJoin");
var MockPot     = artifacts.require("MockPot");

const abi = web3.eth.abi

let globalDAI = null;

const { returnConstructorCurrencies, 
    arrayofcurrencies,
    getNotarizerIDS,
    getDAI,
    getMKR,
    getDSRMANAGER,
    getDAIERC20Address } = setup;
    
module.exports = async function(deployer, network, accounts) {
        
    const isTestnet = deployer.network == "development" || deployer.network == "sepolia" || deployer.network == "sepolia-fork";
    
    const currencyConstants = returnConstructorCurrencies(isTestnet);
    const DAI = getDAI(isTestnet);
    const MKR = getMKR(isTestnet);
    let { DSRPOT, DSRJOIN } = getDSRMANAGER(isTestnet);
    let DAIERC20 = getDAIERC20Address(isTestnet);
    const launchCurrencies = await getCurrencies(deployer, accounts);
    
    if (isTestnet) { 

        DAIERC20 = globalDAI;

        // Deploy mock DSR contracts so DAI transfers don't revert on local ganache
        await deployer.deploy(MockDaiJoin, globalDAI);
        const mockDaiJoinInst = await MockDaiJoin.deployed();
        await deployer.deploy(MockPot);
        const mockPotInst = await MockPot.deployed();
        DSRJOIN = mockDaiJoinInst.address;
        DSRPOT  = mockPotInst.address;
        console.log("\nMock DSR deployed - DSRJOIN:", DSRJOIN, "DSRPOT:", DSRPOT);
    }
    
    await deployer.deploy(PendingImports, currencyConstants[0]);
    const PendingImportsInst = await PendingImports.deployed();

    await deployer.deploy(Imports, currencyConstants[0], currencyConstants[2]);
    const ImportsInst = await Imports.deployed();

    await deployer.deploy(VerusBlake2b);
    await VerusBlake2b.deployed();
    
    await deployer.deploy(VerusSerializer, ...currencyConstants);
    const serializerInst = await VerusSerializer.deployed();
    
    await deployer.deploy(NotarizationSerializer, ...currencyConstants, DAI, MKR);
    const notarizationSerializerInst = await NotarizationSerializer.deployed();
    
    await deployer.deploy(VerusTokenManager, ...currencyConstants, DAIERC20)
    const tokenInst = await VerusTokenManager.deployed();
    
    await deployer.link(VerusBlake2b, VerusNotarizer);
    await deployer.deploy(VerusNotarizer, ...currencyConstants);
    const notarizerInst = await VerusNotarizer.deployed();
    
    await deployer.deploy(VerusMMR);
    await VerusMMR.deployed();
    await deployer.link(VerusMMR, VerusProof);
    await deployer.link(VerusBlake2b, VerusProof);
    await deployer.deploy(VerusProof, ...currencyConstants);
    const ProofInst = await VerusProof.deployed();
    
    await deployer.deploy(VerusCCE, ...currencyConstants, DAIERC20, DSRPOT, DSRJOIN);
    const CCEInst = await VerusCCE.deployed();
    
    await deployer.deploy(ExportManager, ...currencyConstants, DAIERC20);
    const ExportManInst = await ExportManager.deployed();

    await deployer.deploy(CreateExports, ...currencyConstants, DAI, DAIERC20);
    const CreateExportsInst = await CreateExports.deployed();
    
    await deployer.deploy(SubmitImports, ...currencyConstants, DAI, MKR);
    const SubmitImportsInst = await SubmitImports.deployed();
    
    await deployer.deploy(VerusNotaryTools);
    const VerusNotaryToolsInst = await VerusNotaryTools.deployed();

    // Slots 0-9 in ContractType order. UpgradeManager.initialize() refuses to run unless the Delegator holds
    // exactly these, so it is deployed last, with them.
    const slots0to9 = [
        tokenInst.address,
        serializerInst.address,
        ProofInst.address,
        CCEInst.address,
        notarizerInst.address,
        CreateExportsInst.address,
        VerusNotaryToolsInst.address,
        ExportManInst.address,
        SubmitImportsInst.address,
        notarizationSerializerInst.address
    ];

    await deployer.deploy(UpgradeManager, PendingImportsInst.address, ImportsInst.address, slots0to9);
    const UpgradeInst = await UpgradeManager.deployed();

    const allContracts = [...slots0to9, UpgradeInst.address];

    const notarizerIDS = getNotarizerIDS(deployer.network)

    await deployer.deploy(VerusDelegator, ...notarizerIDS, allContracts);

    const VerusDelegatorInst = await VerusDelegator.deployed();
    await VerusDelegatorInst.launchContractTokens(launchCurrencies);
    // UpgradeManager.initialize() (called via replacecontract) extends contracts[] to length 13:
    // pushes PendingImports at slot 11 and Imports at slot 12, and registers all VDXF routes.
    await VerusDelegatorInst.replacecontract(UpgradeInst.address, 10, {gas: 4700000});
    if (deployer.network == "sepolia" || deployer.network == "mainnet" || deployer.network == "mainnet-fork") { 
        await VerusDelegatorInst.replacecontract(CCEInst.address, 3, {gas: 4700000}); // CCE is position 3 in list of contracts
    }

    const settingString = "\ndelegatorcontractaddress=" + VerusDelegatorInst.address + "\n\n" +
        "export const DELEGATOR_ADD = \"" + VerusDelegatorInst.address + "\";";

    console.log("\nSettings to be pasted into *.conf file and website constants \n", settingString);        
};

const getCurrencies = async (deployer, accounts) => {
    
    // if testnetERC is not null then we are running ganache test and need to replace the DAI address with the testnetERC address.
    let isTestnet = deployer.network == "development" || deployer.network == "sepolia" || deployer.network == "sepolia-fork"
    let currencies = arrayofcurrencies(isTestnet);
    const minter = accounts[0]; // use accounts[0] - always valid, deployer.networks.from may be undefined

    if (isTestnet){
        
        await deployer.deploy(Token, "DAI (Testnet)", "DAI");
        const TokenInst = await Token.deployed();
        await TokenInst.mint(minter, "100000000000000000000000");
        console.log("\nDAI DEPLOYED\n", TokenInst.address); 
        currencies[3][1] = TokenInst.address;
        globalDAI = TokenInst.address;
    } 

    if (deployer.network == "development" || deployer.network == "sepolia" || deployer.network == "sepolia-fork") {

        await deployer.deploy(Token, "MKR (Testnet)", "MKR"); //TODO: Replace if there is an offical sepolia ERC20 MKR
        const TokenInst = await Token.deployed();
        await TokenInst.mint(minter, "100000000000000000000000");
        console.log("\nMKR DEPLOYED\n", TokenInst.address); 
        currencies[4][1] = TokenInst.address;
    }

    let data = abi.encodeParameter(
        'tuple(address,address,address,uint8,string,string,uint256)[]',
        currencies);

    return data;
}
