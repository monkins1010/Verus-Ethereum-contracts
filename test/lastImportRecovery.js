/**
 * lastImportRecovery.js
 *
 * Import halt finding 2: the July 2026 exploit import left the last-import record at height 4162638 with a txid that
 * is no Verus export, so the pending export e26e270d (source 4162638-4162847) can never import. The upgrade's
 * LastImportRecovery.restore points the record back at export 7bdd56c5, the last real export imported.
 * The pending export is checked with its real proof components (test/fixtures/export_e26e270d_proof.json, made from
 * the daemon's proof hex with the bridge keeper's deserializer).
 *
 * Run:  ganache-cli, then  truffle test test/lastImportRecovery.js --to 2
 */

'use strict';

const VerusProof = artifacts.require('../contracts/MMR/VerusProof.sol');
const MockLastImportRecovery = artifacts.require('MockLastImportRecovery');
const { id } = require('../migrations/setup.js');

const reverseHex = (h) => '0x' + Buffer.from(h, 'hex').reverse().toString('hex');

const EXPLOIT_TXID = '0x' + 'ab'.repeat(32);   // stands for the stored txid, which matches no export
const EXPLOIT_HASH = '0x' + 'cd'.repeat(32);
const LAST_EXPORT_TXID = reverseHex('7bdd56c52376ae63aa2007e1d8e1694d8413bdc95709dfe442f77285765f5938');
const LAST_EXPORT_TRANSFERS_HASH = reverseHex('39a40883fdb3d62d46da99cd05e383c93aa124f8fd9854f2d27c2116620d59ee');
const PENDING_TRANSFERS_HASH = reverseHex('440787f9114dbb41b7d3d6f6c48980d51221f62ef0a33613d1d305b98ae85053');

const pendingExport = { partialtransactionproof: require('./fixtures/export_e26e270d_proof.json'), serializedTransfers: '0x' };

const expectRevert = async (promise, message, reason = 'revert') => {
    try {
        await promise;
    } catch (e) {
        assert.include(e.message, reason, message);
        return;
    }
    assert.fail('expected revert: ' + message);
};

contract('Import halt finding 2: the last-import record is restored at the upgrade', async () => {
    let vp, mock;
    const record = async () => {
        const r = await mock.lastImportInfo('0x00000000000000000000000037256eef64a0bf17344bcb0cbfcde4bea6746347');
        return { hash: r.hashOfTransfers, txid: r.exporttxid, n: Number(r.exporttxoutnum), height: Number(r.height) };
    };
    const checkPending = () => mock.checkExport.call(vp.address, pendingExport, PENDING_TRANSFERS_HASH);

    before(async () => {
        vp = await VerusProof.new(id.mainnet.VETH, id.mainnet.BRIDGE, id.mainnet.VRSC);
        mock = await MockLastImportRecovery.new();
        await mock.setRecord(EXPLOIT_HASH, EXPLOIT_TXID, 1, 4162638);
    });

    it('with the record the exploit left, the pending export is refused', async () => {
        await expectRevert(checkPending(), 'input does not spend the stored export', 'Input not from last CCE tx');
    });

    it('restore points the record at export 7bdd56c5 (end 4162637, output 0, its transfer hash)', async () => {
        assert.isTrue(await mock.restore.call());
        await mock.restore();
        assert.deepEqual(await record(),
            { hash: LAST_EXPORT_TRANSFERS_HASH, txid: LAST_EXPORT_TXID, n: 0, height: 4162637 });
    });

    it('the pending export then spends the stored export and starts at the stored height plus one', async () => {
        const packed = BigInt((await checkPending()).toString());
        const start = Number(packed & 0xffffffffn), end = Number((packed >> 32n) & 0xffffffffn);
        assert.equal(start, 4162638);
        assert.equal(end, 4162847);
        assert.equal((await record()).height + 1, start, 'isLastCCEInOrder');
    });

    it('restore does nothing once imports have moved the record on', async () => {
        await mock.setRecord(EXPLOIT_HASH, EXPLOIT_TXID, 1, 4162847);
        assert.isFalse(await mock.restore.call());
        await mock.restore();
        assert.equal((await record()).txid, EXPLOIT_TXID);
        assert.equal((await record()).height, 4162847);
    });
});
