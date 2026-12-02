import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createContext, runInContext} from 'node:vm';
import test from 'node:test';

const script = await readFile(new URL('../../assets/mobile_audio.js', import.meta.url), 'utf8');
const marker = 'a=x-rd-mic:1';
const sdp = (direction, marked = false, mid = 'a') => [
  'v=0', 's=-', ...(marked ? [marker] : []), 'm=audio 9 UDP/TLS/RTP/SAVPF 111',
  'a=mid:' + mid, 'a=' + direction, 'a=rtpmap:111 opus/48000/2','',
].join('\r\n');

function harness(host = false) {
  let acquisitions = 0, failCapture = false, pendingCapture;
  const tracks = [];
  const tx = {mid:'a',currentDirection:host?'recvonly':'sendonly',
    sender:{track:null, async replaceTrack(track){ this.track = track; }},
    receiver:{track:{kind:'audio'}}};
  const pc = {signalingState:'stable',connectionState:'connected', getTransceivers:()=>[tx]};
  const document = new EventTarget();
  const window = Object.assign(new EventTarget(),{isSecureContext:true});
  const mediaDevices = { async getUserMedia(constraints) {
    assert.equal(constraints.video,false);
    acquisitions++;
    if (failCapture) throw Error('denied');
    if (pendingCapture) await pendingCapture;
    const track = {kind:'audio', enabled:true,readyState:'live',stop(){this.readyState='ended';}};
    tracks.push(track);
    return {getAudioTracks:()=>[track],getTracks:()=>[track]};
  }};
  runInContext(script,createContext({window,document,navigator:{mediaDevices},Event}));
  const audio=window.mobileAudio;
  audio.prepare(pc,host,true);
  return {audio,pc,tx,window,document,tracks,calls:()=>acquisitions,
    fail:()=>{failCapture=true;},wait:p=>{pendingCapture=p;},
    negotiate:()=>{
      if(host){audio.bindRemote(pc,sdp('sendrecv',true));audio.prepare(pc,true,true);audio.signLocal(pc,sdp('recvonly'));}
      else{audio.signLocal(pc,sdp('sendrecv'));audio.bindRemote(pc,sdp('recvonly',true));}
      audio.activate(pc);
    }};
}

test('negotiation never opens the device; permission refusal never installs a sender',async()=>{
  const h=harness(), a=h.audio;
  const wire=a.signLocal(h.pc,sdp('sendrecv'));
  assert.ok(wire.indexOf(marker)<wire.indexOf('m=audio'));
  a.bindRemote(h.pc,sdp('recvonly',true));
  assert.equal(a.available(h.pc),false);
  a.activate(h.pc);
  assert.equal(a.available(h.pc),true);assert.equal(h.calls(),0);
  h.fail();
  await assert.rejects(a.set(h.pc,true),/denied/);assert.equal(h.tx.sender.track,null);
});
test('legacy, wrong mid, wrong direction and media-level forged attributes cannot enable an uplink',async()=>{
  const h=harness(), a=h.audio;h.negotiate();
  for(const remote of [sdp('recvonly'),sdp('sendonly',true),sdp('recvonly',true,'extra'),
      sdp('recvonly').replace('a=mid:a',marker+'\r\na=mid:a')]){
    a.bindRemote(h.pc,remote);
    assert.equal(a.available(h.pc),false);
    await assert.rejects(a.set(h.pc,true),/未协商/);
  }
  assert.equal(h.calls(),0);
});
test('disabling, backgrounding and closing actually stop captured tracks',async()=>{
  const h=harness(), a=h.audio;h.negotiate();
  assert.equal(await a.set(h.pc,true),true);assert.equal(h.tx.sender.track.enabled,true);
  assert.equal(await a.set(h.pc,false),false);assert.equal(h.tracks[0].readyState,'ended');
  assert.equal(h.tx.sender.track,null);
  await a.set(h.pc,true);
  h.document.hidden=true;h.document.dispatchEvent(new Event('visibilitychange'));
  assert.equal(h.tracks[1].readyState,'ended');
  await assert.rejects(a.set(h.pc,true), /前台/);
  h.document.hidden=false;
  await a.set(h.pc,true);a.close();
  assert.equal(h.tracks[2].readyState,'ended');
  assert.equal(a.available(h.pc),false);
});
test('release during a delayed system prompt invalidates capture before attach',async()=>{
  const h=harness();h.negotiate();
  let resolve;h.wait(new Promise(done=>resolve=done));
  const opened=h.audio.set(h.pc,true);
  await h.audio.set(h.pc,false);resolve();
  assert.equal(await opened,false);
  assert.equal(h.tracks[0].readyState,'ended');assert.equal(h.tx.sender.track,null);
});
test('background and resume while WebView capture is pending requires a fresh user action',async()=>{
  const h=harness();h.negotiate();
  let resolve;h.wait(new Promise(done=>resolve=done));
  const opened=h.audio.set(h.pc,true);
  h.document.hidden=true;h.document.dispatchEvent(new Event('visibilitychange'));
  h.document.hidden=false;h.document.dispatchEvent(new Event('visibilitychange'));
  resolve();
  assert.equal(await opened,false);
  assert.equal(h.tracks[0].readyState,'ended');
  assert.equal(h.tx.sender.track,null);
  assert.equal(await h.audio.set(h.pc,true),true);
  assert.equal(h.calls(),2);
});
test('host accepts opted-in viewer audio and keeps its independent system track',async()=>{
  const h=harness(true),a=h.audio;
  h.tx.sender.track={kind:'audio',source:'system'};
  a.bindRemote(h.pc,sdp('sendrecv',true));a.prepare(h.pc,true,true);
  assert.equal(h.tx.direction,'sendrecv');
  a.signLocal(h.pc,sdp('sendrecv'));a.activate(h.pc);
  assert.equal(a.playable(h.pc,h.tx.receiver.track),true);
  assert.equal(a.available(h.pc),false);
  await assert.rejects(a.set(h.pc,true),/接收/);await a.set(h.pc,false);
  assert.equal(h.tx.sender.track.source,'system');
  a.bindRemote(h.pc,sdp('recvonly'));a.prepare(h.pc,true,true);
  assert.equal(h.tx.direction,'sendonly');assert.equal(a.playable(h.pc,h.tx.receiver.track),false);
  assert.equal(h.calls(),0);
});
