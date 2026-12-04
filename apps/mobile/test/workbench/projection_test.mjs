import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {runInNewContext} from 'node:vm';

const html=await readFile(new URL('../../assets/rtc.html',import.meta.url),'utf8');
const script=[...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].at(-1)[1];
function bridge() {
  const context={window:{addEventListener(){}},document:{querySelector(){return {};}},
    MobileRTC:{postMessage(){}},atob};
  const run=code=>runInNewContext(script+'\n'+code,context);
  return run(`({
    setup(dc, host, armed) { roleHost=host;verified=true;projectionArmed=armed;attach(dc); },
    offer:()=>commands.projectionStart(),send:(seq,data)=>commands.projectionFrame({seq,data}),
    stats:report=>sampleStats(report,null).values,answer:h264Answer
  })`);
}
function channel(overrides={}) {
  return { label:'rd.projection.jpeg.v1',ordered:true,protocol:'',readyState:'open',
    sent:[],send(x){this.sent.push(x);},close(){this.closed=true;},...overrides};
}
test('projection channel requires authorized host and reliable ordered delivery',()=>{
  for(const [host,armed,fields] of [[false,true,{}],[true,false,{}],
    [true,true,{ordered:false}],[true,true,{maxRetransmits:1}]]) {
    const dc=channel(fields);bridge().setup(dc,host,armed);assert.equal(dc.closed,true);
  }
});
test('JPEG is gated by receiver OK, big endian sequence and payload limit',async()=>{
  const b=bridge(),dc=channel();b.setup(dc,true,true);
  const jpeg=Buffer.from([255,216,17,255,217]).toString('base64');
  await assert.rejects(b.send(1,jpeg));await b.offer();assert.deepEqual(dc.sent,['start']);
  await assert.rejects(b.send(1,jpeg));dc.onmessage({data:'ok'});
  await b.send(0x01020304,jpeg);assert.deepEqual([...dc.sent[1]],[1,2,3,4,255,216,17,255,217]);
  await assert.rejects(b.send(2,Buffer.alloc(49153).toString('base64')));
  await assert.rejects(b.send(2,'AA=='));
});
test('known zero, unknown stats and actual RTP output stay distinguishable',()=>{
  const b=bridge();
  for(const [encoded,bytes,sent] of [[0,0,false],[2,100,true],[undefined,undefined,null]]) {
    const report=new Map([['out',{type:'outbound-rtp',kind:'video',framesEncoded:encoded,bytesSent:bytes}]]);
    assert.equal(b.stats(report).videoSent,sent);
  }
  assert.equal(b.stats(new Map([['in',{type:'inbound-rtp',kind:'video',framesDecoded:0,framesPerSecond:60}]])).videoDecoded,false);
  assert.equal(b.stats(new Map([['in',{type:'inbound-rtp',kind:'video',framesDecoded:1}]])).videoDecoded,true);
  assert.equal(b.answer('m=video 9 UDP/TLS/RTP/SAVPF 97\r\na=rtpmap:97 H264/90000\r\n'),true);
  assert.equal(b.answer('m=video 9 UDP/TLS/RTP/SAVPF 97\r\na=rtpmap:97 VP8/90000\r\n'),false);
});
