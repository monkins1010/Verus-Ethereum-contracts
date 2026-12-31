/**
 * feeSplit.js
 *
 * Who gets the bridge fees:
 *   - the 0.003 ETH send fee of sendTransfer / sendTransferDirect: 0.001 to the restitution token and 0.002 exported to
 *     Verus as the transfer's fee, nothing to the notary pool;
 *   - the exporter's third of the import fees: to the restitution token for three years, then until that contract
 *     holds more ETH than it has tokens, then to the exporter for good, with no ETH sent to restitution again.
 * Imports go through the real submitImports -> queue -> vote -> release path, with the proof stubbed (MockImportProof).
 *
 * Run:  ganache -d (deterministic accounts), then  truffle test test/feeSplit.js --to 2
 */

'use strict';

const BNjs = require('bn.js');
const { ReserveTransfer, CurrencyValueMap, TransferDestination } = require('verus-typescript-primitives');
const { id } = require('../migrations/setup.js');

const VerusDelegator = artifacts.require('../contracts/Main/Delegator.sol');
const MockImportProof = artifacts.require('MockImportProof');

const BN = web3.utils.toBN;
const abi = web3.eth.abi;
const VETH = '0x67460C2f56774eD27EeB8685f29f6CEC0B090B00';
const VRSC = '0xA6ef9ea235635E328124Ff3429dB9F9E91b64e2d';
const BRIDGE = id.testnet.BRIDGE;
const VETH_I = 'iCtawpxUiCc2sEupt7Z4u8SDAncGZpgSKm';
const VRSC_I = 'iJhCezBExJHvtyH3fGhNnt2NhU4Ztkf2yq';
const ZERO = '0x0000000000000000000000000000000000000000';
const RESTITUTION = '0xA0f7DC4D7CDe9188818868d11Fa1cd8E34873e56';
const POOL = '0x00000000000000000000000039aDf7BA6E5c91eeef476Bb4aC9417549ba0d51a';
const LAST_TXID = '0x00000000000000000000000037256eef64a0bf17344bcb0cbfcde4bea6746347';
const COMPLETE_KEY = web3.utils.keccak256('veth.restitution.complete');

const SATS_TO_WEI = BN('10000000000');
const COIN = 100000000;
const SEND_FEE = 300000, TO_RESTITUTION = 100000, TO_VERUS = 200000;
const THREE_YEARS = 3 * 365 * 86400;

const rpc = (method, params = []) => new Promise((resolve, reject) =>
    web3.currentProvider.send({ jsonrpc: '2.0', method, params, id: Date.now() },
        (err, res) => (err ? reject(err) : (res.error ? reject(new Error(res.error.message)) : resolve(res)))));
const destKey = (type, address) => '0x' + type.toString(16).padStart(2, '0') + '14' + address.slice(2).toLowerCase();
const feeKey = (key) => '0x01' + key.slice(2).padStart(62, '0');
const wei = (sats) => BN(sats).mul(SATS_TO_WEI);

const PKH = '0x' + 'a1'.repeat(20);
const PROPOSER = destKey(2, '0x' + 'd5'.repeat(20));
const MAIN_WITH_AUX = destKey(0x42, '0x' + 'e4'.repeat(20));   // main destination that carries an aux: not payable
const MAIN = destKey(2, '0x' + 'e4'.repeat(20));
const AUX = destKey(2, '0x' + 'f5'.repeat(20));

contract('Bridge fee split', async (accounts) => {
    const [OWNER, N1, N2, , , USER, PAYEE] = accounts;
    let delegator, methods, snapshotId;

    beforeEach(async () => { snapshotId = (await rpc('evm_snapshot')).result; });
    afterEach(async () => { await rpc('evm_revert', [snapshotId]); });

    const send = (method, from, value = '0') =>
        web3.eth.sendTransaction({ from, to: delegator.address, data: method.encodeABI(), gas: 15000000, value: value.toString() });
    const expectRevert = async (promise, message) => {
        try { await promise; } catch (e) { assert.include(e.message, 'revert', message); return; }
        assert.fail('expected revert: ' + message);
    };
    const pool = async () => BN(await delegator.claimableFees(POOL));
    const credited = async (key) => BN(await delegator.claimableFees(feeKey(key)));
    const ledger = async () => BN((await delegator.verusToERC20mapping(VETH)).tokenIndex);
    const balance = async (a) => BN(await web3.eth.getBalance(a));
    const isComplete = async () => (await delegator.claimableFees(COMPLETE_KEY)).toString() === '1';

    // Stands in for the restitution token: any call returns `supply` (wei) and any ETH is accepted.
    const setRestitution = async (supply, eth) => {
        await rpc('evm_setAccountCode', [RESTITUTION, '0x7f' + BN(supply).toString(16, 64) + '60005260206000f3']);
        await rpc('evm_setAccountBalance', [RESTITUTION, '0x' + BN(eth).toString(16)]);
    };
    const refuseEth = () => rpc('evm_setAccountCode', [RESTITUTION, '0x60006000fd']);

    const changes = async (action) => {
        const read = async () => [await pool(), await ledger(), await balance(RESTITUTION), await balance(delegator.address)];
        const before = await read();
        await action();
        const [p, l, r, held] = (await read()).map((v, i) => v.sub(before[i]));
        return { pool: p.toString(), ledger: l.toString(), restitution: r.toString(), held: held.toString() };
    };
    const lastTransfer = async () => {
        const [start, end] = [await delegator.cceLastStartHeight(), await delegator.cceLastEndHeight()];
        const sets = await methods.getReadyExportsByRange(start.toString(), end.addn(10).toString()).call();   // the end is exclusive
        const transfers = sets[sets.length - 1].transfers;
        return transfers[transfers.length - 1];
    };

    const prelaunchTransfer = (amount) => ({
        version: 1, currencyvalue: { currency: VETH, amount }, flags: 1, feecurrencyid: VRSC, fees: 2000000,
        destination: { destinationtype: 2, destinationaddress: PKH }, destcurrencyid: VRSC, destsystemid: ZERO, secondreserveid: ZERO,
    });
    const launchedTransfer = (amount, fees = SEND_FEE) => ({
        version: 1, currencyvalue: { currency: VETH, amount }, flags: 1, feecurrencyid: VETH, fees,
        destination: { destinationtype: 2, destinationaddress: PKH }, destcurrencyid: BRIDGE, destsystemid: ZERO, secondreserveid: ZERO,
    });

    const submitImport = async (fees, { main = MAIN_WITH_AUX, aux = AUX, launched = true } = {}) => {
        const start = Number((await delegator.lastImportInfo(LAST_TXID)).height) + 1;
        const cce = BN(start).or(BN(start).shln(32)).or(BN(1).shln(64)).or(BN(1).shln(96));
        const proof = await MockImportProof.new(cce.toString(), main, aux, PROPOSER, 128, launched);
        await delegator.replacecontract(proof.address, 2, { from: OWNER, gas: 6000000 });
        const transfer = new ReserveTransfer({
            values: new CurrencyValueMap({ valueMap: new Map([[VETH_I, new BNjs(COIN)]]), multivalue: false }),
            version: new BNjs(1), flags: new BNjs(1), feeCurrencyID: VETH_I, feeAmount: new BNjs(fees),
            transferDestination: new TransferDestination({ type: new BNjs(9), destinationBytes: Buffer.from(PAYEE.slice(2), 'hex') }),
            destCurrencyID: VETH_I,
        });
        const txid = web3.utils.randomHex(32);
        await send(methods.submitImports({
            partialtransactionproof: {
                version: 1, typeC: 2,
                txproof: [{ branchType: 2, proofSequence: { CMerkleBranchBase: 2, nIndex: 0, nSize: 1, extraHashes: 0, branch: [] } }],
                components: [{ elType: 1, elIdx: 0, elProof: [],
                    elVchObj: txid + '01' + '04000080' + '00000000' + '00000000' + '01000000' + '00000000' + '00000000' }],
            },
            serializedTransfers: '0x' + transfer.toBuffer().toString('hex'),
        }), OWNER);
        return txid;
    };
    const release = async (txid) => {
        await rpc('evm_increaseTime', [3601]);
        await rpc('evm_mine');
        const vote = methods.setVerusData(abi.encodeParameters(['bytes32', 'bool'], [txid, true]), 'approveOrRejectAcceptedImport');
        await send(vote, N1);
        await send(vote, N2);
        assert.isTrue(await delegator.checkImport(txid));
        assert.equal((await delegator.storageGlobal(web3.utils.soliditySha3(web3.utils.keccak256('pending.import'), txid))) || '0x', '0x', 'released');
    };
    const runImport = async (options) => release(await submitImport(20000000, options));   // 0.2 vETH: far above the gas cost
    const threeYearsOn = async () => { await rpc('evm_increaseTime', [THREE_YEARS + 60]); await rpc('evm_mine'); };

    before(async () => {
        delegator = await VerusDelegator.deployed();
        methods = new web3.eth.Contract(VerusDelegator.abi, delegator.address).methods;
        await send(methods.sendTransfer(prelaunchTransfer(20 * COIN)), USER, wei(20 * COIN + SEND_FEE));
    });

    describe('send fee, before launch (Verus is paid in VRSC)', () => {
        it('unchanged: the ETH fee goes to the notary pool and the VRSC fee to Verus', async () => {
            const c = await changes(() => send(methods.sendTransfer(prelaunchTransfer(COIN)), USER, wei(COIN + SEND_FEE)));
            assert.deepEqual(c, { pool: String(SEND_FEE), ledger: String(COIN + SEND_FEE), restitution: '0',
                held: wei(COIN + SEND_FEE).toString() });
            assert.equal((await lastTransfer()).fees, '2000000');
        });
    });

    describe('send fee, after launch', () => {
        beforeEach(async () => { await submitImport(0); });   // switches the bridge to its launched state
        const expected = { pool: '0', ledger: String(COIN + SEND_FEE - TO_RESTITUTION),
            restitution: wei(TO_RESTITUTION).toString(), held: wei(COIN + SEND_FEE - TO_RESTITUTION).toString() };

        it('sendTransfer: the user still pays 0.003, and what is exported equals the ETH kept', async () => {
            const c = await changes(() => send(methods.sendTransfer(launchedTransfer(COIN)), USER, wei(COIN + SEND_FEE)));
            assert.deepEqual(c, expected);
            const exported = await lastTransfer();
            assert.equal(exported.fees, String(TO_VERUS));
            assert.equal(exported.currencyvalue.amount, String(COIN));
            const mintedOnVerus = Number(exported.currencyvalue.amount) + Number(exported.fees);
            assert.equal(mintedOnVerus, Number(c.ledger), 'nothing minted on Verus without ETH behind it');
        });

        it('sendTransferDirect splits the fee the same way', async () => {
            const toI = (hex) => require('verus-typescript-primitives').toBase58Check(Buffer.from(hex.slice(2), 'hex'), 102);
            const serialized = new ReserveTransfer({
                values: new CurrencyValueMap({ valueMap: new Map([[VETH_I, new BNjs(COIN)]]), multivalue: false }),
                version: new BNjs(1), flags: new BNjs(1), feeCurrencyID: VETH_I, feeAmount: new BNjs(SEND_FEE),
                transferDestination: new TransferDestination({ type: new BNjs(2), destinationBytes: Buffer.from(PKH.slice(2), 'hex') }),
                destCurrencyID: toI(BRIDGE),
            }).toBuffer().toString('hex');
            const c = await changes(() => send(methods.sendTransferDirect('0x' + serialized), USER, wei(COIN + SEND_FEE)));
            assert.deepEqual(c, expected);
            assert.equal((await lastTransfer()).fees, String(TO_VERUS));
        });

        it('a fee offered above 0.003 still goes to Verus', async () => {
            await send(methods.sendTransfer(launchedTransfer(COIN, SEND_FEE + 5000)), USER, wei(COIN + SEND_FEE + 5000));
            assert.equal((await lastTransfer()).fees, String(TO_VERUS + 5000));
        });

        it('a fee below 0.003, or not covered by the ETH sent, is refused', async () => {
            await expectRevert(send(methods.sendTransfer(launchedTransfer(COIN, SEND_FEE - 1)), USER, wei(COIN + SEND_FEE)), 'low fee');
            await expectRevert(send(methods.sendTransfer(launchedTransfer(COIN)), USER, wei(COIN + SEND_FEE - 1)), 'short payment');
        });

        it('a return fee is exported in full and is not split', async () => {
            const returnFee = 1000000;   // 0.01 vETH
            const le = Buffer.alloc(8); le.writeBigUInt64LE(BigInt(returnFee));
            const destinationaddress = '0x' + PAYEE.slice(2) + VETH.slice(2) + '00'.repeat(20) + le.toString('hex') + '01160214' + PKH.slice(2);
            const transfer = { ...launchedTransfer(COIN), flags: 3, destcurrencyid: BRIDGE,
                destination: { destinationtype: 9 + 128 + 64, destinationaddress } };
            const c = await changes(() => send(methods.sendTransfer(transfer), USER, wei(COIN + SEND_FEE + returnFee)));
            assert.equal(c.pool, '0');
            assert.equal(c.ledger, String(COIN + returnFee + SEND_FEE - TO_RESTITUTION));
            const exported = await lastTransfer();
            assert.equal(exported.fees, String(TO_VERUS));
            assert.equal(exported.destination.destinationaddress.toLowerCase(), destinationaddress.toLowerCase());
        });

        it('if the restitution token refuses the ETH, the transfer goes through and Verus gets that share', async () => {
            await refuseEth();
            const c = await changes(() => send(methods.sendTransfer(launchedTransfer(COIN)), USER, wei(COIN + SEND_FEE)));
            assert.deepEqual(c, { pool: '0', ledger: String(COIN + SEND_FEE), restitution: '0',
                held: wei(COIN + SEND_FEE).toString() });
            assert.equal((await lastTransfer()).fees, String(SEND_FEE));
        });
    });

    describe('the exporter\'s third of the import fees', () => {
        const near = (a, b) => assert.isTrue(BN(a).sub(BN(b)).abs().lten(2), `${a} ~ ${b}`);

        it('first three years: all of it goes to restitution, even if that is already fully funded', async () => {
            await setRestitution(wei(COIN), wei(5 * COIN));
            const proposerBefore = await credited(PROPOSER);
            const c = await changes(() => runImport());
            const third = (await credited(PROPOSER)).sub(proposerBefore);
            assert.isTrue(third.gtn(0));
            near(BN(c.restitution).div(SATS_TO_WEI), third);
            assert.equal((await credited(AUX)).toString(), '0');
            assert.equal((await credited(MAIN)).toString(), '0');
            assert.isFalse(await isComplete());
        });

        it('after three years it still goes to restitution while the ETH held is not more than the tokens', async () => {
            await threeYearsOn();
            await setRestitution(wei(5 * COIN), wei(5 * COIN));   // equal is not enough
            const c = await changes(() => runImport());
            assert.isTrue(BN(c.restitution).gtn(0));
            assert.equal((await credited(AUX)).toString(), '0');
            assert.isFalse(await isComplete());
        });

        it('once it holds more, the exporter gets the whole third, whichever key is payable', async () => {
            await threeYearsOn();
            await setRestitution(wei(5 * COIN), wei(5 * COIN).addn(1));
            const proposerBefore = await credited(PROPOSER);
            let c = await changes(() => runImport());
            const third = (await credited(PROPOSER)).sub(proposerBefore);
            assert.equal(c.restitution, '0');
            near(await credited(AUX), third);
            assert.isTrue(await isComplete());

            c = await changes(() => runImport({ main: MAIN, aux: '0x0' }));
            assert.equal(c.restitution, '0');
            assert.isTrue((await credited(MAIN)).gtn(0), 'an exporter without an aux is paid on its main key');
        });

        it('then no ETH is ever sent there again, by imports or by the send fee, even if its balance drops', async () => {
            await threeYearsOn();
            await setRestitution(wei(5 * COIN), wei(6 * COIN));
            await runImport();
            await setRestitution(wei(5 * COIN), 0);
            assert.equal((await changes(() => runImport())).restitution, '0');
            const c = await changes(() => send(methods.sendTransfer(launchedTransfer(COIN)), USER, wei(COIN + SEND_FEE)));
            assert.equal(c.restitution, '0');
            assert.equal(c.pool, '0');
            assert.equal((await lastTransfer()).fees, String(SEND_FEE), 'all of the send fee goes to Verus');
        });

        it('a restitution address without a readable supply never triggers the switch', async () => {
            await threeYearsOn();
            await rpc('evm_setAccountBalance', [RESTITUTION, '0x' + wei(COIN).toString(16)]);
            const c = await changes(() => runImport());
            assert.isTrue(BN(c.restitution).gtn(0));
            assert.isFalse(await isComplete());
        });
    });
});
