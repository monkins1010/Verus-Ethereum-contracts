const fs = require('fs');
const path = require('path');
/**
 * verusProofRules.js
 *
 * Release-readiness review, finding H4: the proof and export-output checks follow the daemon's rules.
 *  - The export output is rebuilt from a mainnet export, one field changed per case, and passed to
 *    checkExportAndTransfers (COptCCParams / CCrossChainExport / script-shape rules).
 *  - The block-level proof (version, type, three branches) is checked through MockBlockProofHarness, which calls the
 *    same VerusBlockProof.validate that proveImports runs.
 *
 * Run:  ganache-cli, then  truffle test test/verusProofRules.js --to 2
 */

'use strict';

const VerusProof = artifacts.require('../contracts/MMR/VerusProof.sol');
const VerusMMR = artifacts.require('VerusMMR');
const MockBlockProofHarness = artifacts.require('MockBlockProofHarness');
const { id } = require('../migrations/setup.js');

const expectRevert = async (promise, message) => {
    try {
        await promise;
    } catch (e) {
        assert.include(e.message, 'revert', message);
        return;
    }
    assert.fail('expected revert: ' + message);
};

// ── export output builder (mainnet export, split into its parts) ─────────────────────────────────
const MASTER = '04030001011452047d0db35c330271aae70bedce996b5239ca5c';
const PARAMS_HEADER = '030c0101';                                    // version 3, EVAL_CROSSCHAIN_EXPORT, m 1, n 1
const KEY20 = '52047d0db35c330271aae70bedce996b5239ca5c';
const CCE_HEAD =                                                     // nVersion .. exporter (with aux dests)
    '01008000' + '1af5b8015c64d39ab44c60ead8317f9f5a9b6c4c' +
    '43d51478538c7ce6d29fa4a49ce4e7650c0bb02ee5bc298f181639ccb72eb13d' +
    '454cb83913d688795e237837d30258d11ea7c752' + '454cb83913d688795e237837d30258d11ea7c752' +
    '441463bb9f612be23a8f51aad6d62ec8b8342ddba6ac0123012103dcf755d26e1e8a274bde940e9d242d99fa212e31c090437af86bdd7ec021e110';
const FIRST_INPUT = '01000000';
const CCE_COUNTS_HEIGHTS = '01000000' + '80f7b731' + '80f7bc3c';       // numInputs, VARINT heights
const CCE_TAIL =                                                     // totalFees, totalAmounts, totalBurned, reserveTransfers
    '01454cb83913d688795e237837d30258d11ea7c7523b64030000000000' +
    '01454cb83913d688795e237837d30258d11ea7c752bb54fe0200000000' +
    '01454cb83913d688795e237837d30258d11ea7c752bb54fe020000000000';
const HASHED_TRANSFERS = '0x43d51478538c7ce6d29fa4a49ce4e7650c0bb02ee5bc298f181639ccb72eb13d';

const le16 = (n) => (n & 0xff).toString(16).padStart(2, '0') + (n >> 8).toString(16).padStart(2, '0');
const push = (hex) => {
    const n = hex.length / 2;
    if (n <= 75) return n.toString(16).padStart(2, '0') + hex;
    if (n <= 255) return '4c' + n.toString(16).padStart(2, '0') + hex;
    return '4d' + le16(n) + hex;
};
const compactSize = (n) => (n < 253 ? n.toString(16).padStart(2, '0') : 'fd' + le16(n));

function exportOutput({
    header = PARAMS_HEADER, key = KEY20, cceVersion = '0100', firstInput = FIRST_INPUT, tail = CCE_TAIL,
    afterCce = '', afterParams = '75', afterScript = '',
} = {}) {
    const cce = cceVersion + CCE_HEAD.slice(4) + firstInput + CCE_COUNTS_HEIGHTS + tail;
    const params = push(header) + push(key) + push(cce) + afterCce;
    const script = push(MASTER) + 'cc' + push(params) + afterParams;
    return '0x' + '0000000000000000' + compactSize(script.length / 2) + script + afterScript;
}

const importWith = (output) => ({
    partialtransactionproof: {
        version: 3, typeC: 2, txproof: [],
        components: [
            { elType: 1, elIdx: 0, elVchObj: '0x00', elProof: [] },
            { elType: 2, elIdx: 0, elVchObj: '0x' + '00'.repeat(36), elProof: [] },
            { elType: 4, elIdx: 0, elVchObj: output, elProof: [{
                branchType: 2, proofSequence: { CMerkleBranchBase: 2, nIndex: 1, nSize: 6, extraHashes: 0, branch: [] } }] },
        ],
    },
    serializedTransfers: '0x',
});

contract('H4: export output follows the daemon rules', async () => {
    let vp;
    const accepts = (output) => vp.checkExportAndTransfers.call(importWith(output), HASHED_TRANSFERS);

    before(async () => {
        vp = await VerusProof.new(id.mainnet.VETH, id.mainnet.BRIDGE, id.mainnet.VRSC);
    });

    it('control: the rebuilt mainnet export is byte-identical and accepted', async () => {
        assert.equal(exportOutput().length, 2 + 331 * 2, 'fixture rebuilt at its original size');
        const result = await accepts(exportOutput());
        const packed = BigInt(result[0].toString());
        assert.notEqual(Number(packed & 0xffffffffn), 0, 'sourceHeightStart read');
        assert.equal(Number((packed >> 96n) & 0xffffffffn), 1, 'numInputs read');
    });

    it('COptCCParams version must be exactly 3', async () => {
        await expectRevert(accepts(exportOutput({ header: '040c0101' })), 'version 4');
        await expectRevert(accepts(exportOutput({ header: '020c0101' })), 'version 2');
    });

    it('m may not exceed n', async () => {
        await expectRevert(accepts(exportOutput({ header: '030c0201' })), 'm 2 of n 1');
        await accepts(exportOutput({ header: '030c0001' }));
    });

    it('the key must be a form COptCCParams accepts', async () => {
        await accepts(exportOutput({ key: '02' + '11'.repeat(32) }));             // 33-byte compressed key
        await accepts(exportOutput({ key: '04' + '11'.repeat(20) }));             // 21-byte ID
        await accepts(exportOutput({ key: '01' + '03' + '11'.repeat(32) }));      // 34-byte typed public key
        await expectRevert(accepts(exportOutput({ key: '04' + '11'.repeat(32) })), '33 bytes, bad prefix');
        await expectRevert(accepts(exportOutput({ key: '06' + '11'.repeat(20) })), '21 bytes, unknown type');
        await expectRevert(accepts(exportOutput({ key: '02' + '11'.repeat(33) })), '34 bytes, not a typed key');
        await expectRevert(accepts(exportOutput({ key: '11'.repeat(19) })), '19 bytes');
    });

    it('the export must be the last push of the params, which the closing OP_DROP alone follows', async () => {
        await expectRevert(accepts(exportOutput({ afterCce: '01ab' })), 'extra push inside the params');
        await expectRevert(accepts(exportOutput({ afterParams: '01ab7575' })), 'extra push and drop after the params');
        await expectRevert(accepts(exportOutput({ afterScript: '00' })), 'bytes after the script');
    });

    it('CCrossChainExport version must be exactly 1', async () => {
        await expectRevert(accepts(exportOutput({ cceVersion: '0200' })), 'nVersion 2');
    });

    it('firstInput may not be below -1', async () => {
        await accepts(exportOutput({ firstInput: 'ffffffff' }));
        await expectRevert(accepts(exportOutput({ firstInput: 'feffffff' })), 'firstInput -2');
    });

    it('the fields after the heights must still fit in the export', async () => {
        await accepts(exportOutput({ tail: '00000000' }));
        await expectRevert(accepts(exportOutput({ tail: '000000' })), 'three bytes left');
    });
});

// Reads the version, type and block-level branches of a daemon CPartialTransactionProof; components are not needed here.
function readChainProof(hex) {
    const b = Buffer.from(hex, 'hex');
    let o = 0;
    const u8 = () => b[o++];
    const varint = () => { let n = 0; for (;;) { const c = u8(); n = n * 128 + (c & 0x7f); if (!(c & 0x80)) return n; n++; } };
    const compact = () => { const c = u8(); if (c < 0xfd) return c; const n = b.readUInt16LE(o); o += 2; return n; };
    const version = u8(), typeC = u8();
    const count = b.readUInt32LE(o); o += 4;
    const txproof = [];
    for (let i = 0; i < count; i++) {
        const branchType = u8(), base = u8();
        const nIndex = varint(), nSize = varint();
        const branch = [];
        for (let n = compact(); n > 0; n--, o += 32) branch.push('0x' + b.slice(o, o + 32).toString('hex'));
        txproof.push({ branchType, proofSequence: { CMerkleBranchBase: base, nIndex, nSize, extraHashes: base === 3 ? 1 : 0, branch } });
    }
    return { version, typeC, txproof, components: [] };
}

contract('H4: block proof follows the daemon rules', async () => {
    let harness;
    let powerLen;
    const PENDING_START = 4162638;   // the last export mined before solution version 9
    const NEXT_START = 4162848;
    const at = (p, start = NEXT_START) => [p, start];
    const H = (b) => '0x' + b.repeat(32);
    const branch = (n, b = 'ab') => Array.from({ length: n }, () => H(b));
    const proof = (over = {}) => {
        const p = {
            version: 3, typeC: 2, components: [],
            txproof: [
                { branchType: 2, proofSequence: { CMerkleBranchBase: 2, nIndex: 3, nSize: 5, extraHashes: 0, branch: branch(3) } },
                { branchType: 2, proofSequence: { CMerkleBranchBase: 2, nIndex: 0, nSize: 2, extraHashes: 0, branch: branch(1) } },
                { branchType: 3, proofSequence: { CMerkleBranchBase: 3, nIndex: 100, nSize: 150, extraHashes: 1, branch: branch(powerLen) } },
            ],
        };
        if (over.edit) over.edit(p);
        return p;
    };

    before(async () => {
        await MockBlockProofHarness.link(await VerusMMR.deployed());
        harness = await MockBlockProofHarness.new();
        powerLen = Number((await (await VerusMMR.deployed()).GetMMRProofIndex(100, 150, 1))[1]);
        assert.isAbove(powerLen, 1);
    });

    it('control: a chain proof shaped as the daemon builds it is accepted', async () => {
        await harness.validate(...at(proof()));
    });

    it('version 3 is required, except version 2 for the last export mined before solution version 9', async () => {
        const v2 = () => proof({ edit: p => { p.version = 2; } });
        await harness.validate(proof(), PENDING_START);
        await harness.validate(v2(), PENDING_START);
        await expectRevert(harness.validate(v2(), NEXT_START), 'version 2 after the pending export');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.version = 4; } }))), 'version 4');
    });

    it('the real proof of pending export e26e270d (block 4162849, version 2) passes only as that export', async () => {
        const real = readChainProof(fs.readFileSync(path.join(__dirname, 'fixtures/export_e26e270d_proof.hex'), 'utf8').trim());
        assert.equal(real.version, 2);
        assert.equal(real.txproof[2].proofSequence.nIndex, 4162849);
        await harness.validate(real, PENDING_START);
        await expectRevert(harness.validate(real, NEXT_START), 'version 2 for a later export');
    });

    it('the proof type must be PBaaS and carry exactly three branches', async () => {
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.typeC = 3; } }))), 'ETH type');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof.pop(); } }))), 'two branches');
    });

    it('each branch has the daemon type, and extra hashes follow the type, not the prover', async () => {
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[2].branchType = 2; } }))), 'power branch typed as node');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[1].branchType = 3; } }))), 'bridge typed as power');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[0].branchType = 4; } }))), 'tx branch typed ETH');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[2].proofSequence.extraHashes = 0; } }))), 'power without extra');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[0].proofSequence.extraHashes = 1; } }))), 'node with extra');
    });

    it('the bridge and power branches have the expected length', async () => {
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[1].proofSequence.branch.push(H('cd')); } }))), 'long bridge');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[2].proofSequence.branch.pop(); } }))), 'short power branch');
        await expectRevert(harness.validate(...at(proof({ edit: p => { p.txproof[2].proofSequence.nIndex = 150; } }))), 'index outside the view');
    });
});
