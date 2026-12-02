import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {runInNewContext} from 'node:vm';

const html = await readFile(new URL('../../assets/rtc.html', import.meta.url), 'utf8');
const script = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].at(-1)[1];
const sample = runInNewContext(script + '\nsampleStats', {
  window: {addEventListener() {}},
  document: {querySelector() { return {}; }},
  MobileRTC: {postMessage() {}},
});

test('selected ICE pair and video counters supply the HUD without substituting sender data', () => {
  for (const [candidate, path] of [['host','lan'], ['prflx','p2p'], ['srflx','p2p'], ['relay','relay']]) {
    const report = new Map([
      ['transport', {type:'transport', selectedCandidatePairId:'second'}],
      ['first', {type:'candidate-pair', nominated:true, state:'succeeded', currentRoundTripTime:10}],
      ['second', {type:'candidate-pair', localCandidateId:'local', remoteCandidateId:'remote', currentRoundTripTime:.0215}],
      ['local', {candidateType:'host'}], ['remote', {candidateType:candidate}],
      ['video', {type:'inbound-rtp', kind:'video', transportId:'transport', framesDecoded:20, totalDecodeTime:.04, framesPerSecond:29.5, frameWidth:640, frameHeight:360}],
      ['tx', {type:'outbound-rtp', kind:'video', framesEncoded:8, totalEncodeTime:.032}],
    ]);
    const {values} = sample(report, null);
    assert.equal(values.path, path);
    assert.equal(values.network_ms, 21.5);
    assert.equal(values.decode_ms, 2);
    assert.equal(values.sender.encode_ms, 4);
    assert.equal(values.fps, 29.5);
    assert.equal(values.width, 640);
    assert.equal(values.height, 360);
  }
  const noSamples = sample(new Map(), null).values;
  for (const field of ['path','network_ms','decode_ms','fps','width','height']) {
    assert.equal(noSamples[field], null);
  }
  assert.equal(noSamples.sender.encode_ms, null);
});
