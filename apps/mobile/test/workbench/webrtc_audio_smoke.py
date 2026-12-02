"""Negotiate two real browser peers over loopback using a synthetic microphone.

Run with Python Playwright installed:
python3 test/workbench/webrtc_audio_smoke.py --chrome '/path/to/chrome'
"""
import argparse
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import threading
import time

from playwright.sync_api import sync_playwright

ASSETS = Path(__file__).resolve().parents[2] / "assets"
AUDIO_JS = (ASSETS / "mobile_audio.js").read_bytes()
BRIDGE = b"""<script>
window.events = []; window.requests = new Map(); window.serial = 0;
window.MobileRTC = {postMessage(raw) {
  const event = JSON.parse(raw);
  if(event.type === 'reply') {
    const [done,fail] = requests.get(event.id);
    requests.delete(event.id);
    if(event.error) fail(Error(event.error)); else done(event.result);
  } else events.push(event);
}};
window.ask=(method,args={})=>new Promise((done,fail)=>{
  const id=++serial;requests.set(id,[done,fail]);window.runCommand(id,method,args);
});
</script>"""
WORKSPACE_PAGE = (ASSETS / "rtc.html").read_bytes().replace(
    b"/* MOBILE_AUDIO_LIBRARY */", AUDIO_JS).replace(b"<body>",b"<body>"+BRIDGE)
PAGE = b"""<!doctype html><meta charset="utf-8"><script src="/audio.js"></script>
<script>
async function setup(host) {
  window.host = host;
  window.pc = new RTCPeerConnection({iceServers:[],bundlePolicy:'max-bundle'});
  if (!host) pc.addTransceiver('audio',{direction:'recvonly'});
  mobileAudio.prepare(pc,host,true);
}
async function local() {
  mobileAudio.prepare(pc,host,true);
  const desc=host?await pc.createAnswer():await pc.createOffer();
  await pc.setLocalDescription(desc);
  if (pc.iceGatheringState!=='complete') await new Promise((resolve,reject)=>{
    const deadline=setTimeout(()=>reject(Error('ICE gathering timeout')),8000);
    pc.onicegatheringstatechange=()=>{
      if(pc.iceGatheringState==='complete'){clearTimeout(deadline);resolve();}
    };
  });
  return mobileAudio.signLocal(pc,pc.localDescription.sdp);
}
async function remote(sdp) {
  mobileAudio.bindRemote(pc,sdp);
  await pc.setRemoteDescription({type:host?'offer':'answer',sdp});
}
async function packets() {
  const all=Array.from((await pc.getStats()).values());
  return all.find(r=>r.type==='inbound-rtp' && r.kind==='audio')?.packetsReceived || 0;
}
</script>"""


class PageHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ["/", "/audio.js", "/rtc"]:
            self.send_error(404)
            return
        asset = self.path == "/audio.js"
        self.send_response(200)
        self.send_header("Content-Type", "application/javascript" if asset else "text/html")
        self.end_headers()
        self.wfile.write(AUDIO_JS if asset else WORKSPACE_PAGE if self.path == "/rtc" else PAGE)

    def log_message(self, *args):
        pass


def command(page, method, arguments=None):
    return page.evaluate("([name,args]) => ask(name,args)", [method, arguments or {}])


def wait_until(page, expression):
    deadline=time.monotonic()+12
    while not page.evaluate(expression):
        if time.monotonic()>deadline:
            raise TimeoutError(f"RTC document did not satisfy {expression}")
        time.sleep(.05)


def test_workspace(context, origin):
    unsupported = context.new_page()
    unsupported.add_init_script("window.MediaStream=undefined")
    unsupported.goto(origin+"rtc")
    wait_until(unsupported, "events.some(e=>e.type==='loaded')")
    assert unsupported.evaluate("""async () => {
      try { await ask('init',{}); return false; }
      catch(e) { return e.message.includes('不支持安全 WebRTC'); }
    }""")
    unsupported.close()
    viewer, host = context.new_page(), context.new_page()
    for page in [viewer, host]:
        page.goto(origin+"rtc")
    exercise_workspace(viewer, host)
    for page in [viewer, host]:
        page.close()


def exercise_workspace(viewer, host):
    for page, role in [(viewer, False), (host, True)]:
        command(page,"init",{"host":role,"audio":True,"width":320,"height":180,
                             "iceServers":[],"input":True,"files":True,"terminal":not role})

    # This fixture peer implements exactly one gamepad response and a read-only
    # terminal list. Neither opens a physical device or starts a host process.
    host.evaluate("""() => {
      const base=pc.ondatachannel;
      pc.ondatachannel=e=>{
        const dc=e.channel;
        if(dc.label==='rd.gamepad.v1'){
          dc.binaryType='arraybuffer';
          dc.onmessage=({data})=>{
            window.padBytes=[...new Uint8Array(data)];
            dc.send(Uint8Array.from([19,0,0,0,0,1,0,0,0,1,0,16,0,32,0,50]));
          };
        }else if(dc.label==='rd.term.v1'){
          dc.onmessage=({data})=>{
            const req=JSON.parse(data);
            if(dc.ordered && dc.maxRetransmits==null && dc.maxPacketLifeTime==null &&
                req.v==='rd.term.v1' && req.op==='term.list' && req.id===7){
              dc.send(JSON.stringify({v:req.v,id:req.id,op:'term.list',tabs:[]}));
            }
          };
        }else base.call(pc,e);
      };
    }""")
    offer = command(viewer, "local", {"host":False,"input":True})
    command(host,"remote",{"type":"offer","sdp":offer})
    answer = command(host, "local", {"host":True})
    answer = answer.replace("m=", "a=x-rd-gamepad:1\r\nm=", 1)
    command(viewer,"remote",{"type":"answer","sdp":answer})
    for page, remote in [(viewer,host),(host,viewer)]:
        wait_until(page,"events.some(e => e.type === 'ice' && !e.candidate)")
        candidates=page.evaluate("events.filter(e => e.type === 'ice' && e.candidate).map(e => e.candidate)")
        for candidate in candidates:
            command(remote,"add",{"candidate":candidate["candidate"],"mid":candidate["sdpMid"],
                                  "ufrag":candidate.get("usernameFragment")})

    for page, remote_sdp in [(viewer,answer),(host,offer)]:
        wait_until(page,"events.some(e => e.type === 'channels')")
        fp=next(line.split(" ")[1].replace(":","").lower() for line in remote_sdp.splitlines()
                if line.startswith("a=fingerprint:sha-256 "))
        command(page,"verify",{"fingerprint":fp})
        info=command(page,"play")
        assert info["microphone"] == (page == viewer), info

    # Confirm the UI's data channel adapter really reaches the opposite runtime.
    frame={"v":1,"type":"session.ready","id":"00000000-0000-4000-8000-000000000001",
           "sid":"00000000-0000-4000-8000-000000000002","generation":1,"seq":1,
           "payload":{"answer_hash":"a"*64,"extensions":["rd.term.v1"]}}
    for page, peer in [(viewer,host),(host,viewer)]:
        command(page,"send",{"label":"rd.ctrl.v1","frame":frame})
        wait_until(peer,"events.some(e => e.type==='message' && e.label==='rd.ctrl.v1' && e.frame.type==='session.ready')")
    motion={**frame,"type":"input.motion","payload":{"x_total":14,"y_total":-7}}
    command(viewer,"send",{"label":"rd.motion.v1","frame":motion})
    wait_until(host,"events.some(e=>e.type==='message' && e.label==='rd.motion.v1' && e.frame.payload.y_total===-7)")
    vectors=json.loads((ASSETS.parents[2]/"protocol/v1/vectors.json").read_text())
    chunk=base64.b64encode(bytes.fromhex(vectors["file_chunk"]["wire_hex"])).decode()
    command(viewer,"send",{"label":"rd.file.v1","bytes":chunk})
    wait_until(host,f"events.some(e=>e.type==='chunk' && e.data==='{chunk}')")
    wait_until(viewer,"events.some(e=>e.type==='extension' && e.label==='rd.fs.v1' && e.open)")
    command(viewer,"send",{"label":"rd.fs.v1","frame":{"method":"fs.list","params":{"path":""}}})
    wait_until(host,"events.some(e=>e.type==='fs' && e.frame.method==='fs.list')")
    wait_until(viewer,"events.some(e=>e.type==='extension' && e.label==='rd.gamepad.v1' && e.open)")
    pad=bytes([16,0,0,0,0,1,0,0,0,0])
    command(viewer,"send",{"label":"rd.gamepad.v1","bytes":base64.b64encode(pad).decode()})
    wait_until(viewer,"events.some(e=>e.type==='rumble' && atob(e.data).length===16)")
    assert host.evaluate("window.padBytes")==list(pad)
    command(viewer,"terminalOpen")
    wait_until(viewer,"events.some(e=>e.type==='extension' && e.label==='rd.term.v1' && e.open && e.ordered && e.reliable)")
    command(viewer,"terminalSend",{"wire":json.dumps({"v":"rd.term.v1","op":"term.list","id":7})})
    wait_until(viewer,"events.some(e=>e.type==='terminal' && JSON.parse(e.wire).id===7)")
    assert command(viewer,"microphone",{"enabled":True})
    jpeg=host.evaluate("""() => {
      const img=document.createElement('canvas');img.width=320;img.height=180;
      const c=img.getContext('2d');c.fillStyle='#b4edca';c.fillRect(0,0,320,180);
      return img.toDataURL('image/jpeg').split(',')[1];
    }""")
    report="""async (kind) => {
      const all = await pc.getStats();
      const item=[...all.values()].find(s => s.type === 'inbound-rtp' && s.kind === kind);
      return [item?.packetsReceived || 0, item?.framesDecoded || 0, all.get(item?.codecId)?.mimeType || ''];
    }"""
    deadline=time.monotonic()+14
    audio=video=[0,0,""]
    while time.monotonic()<deadline:
        command(host,"draw",{"data":jpeg})
        audio=host.evaluate(report,"audio")
        video=viewer.evaluate(report,"video")
        if audio[0]>2 and video[1]>0: break
        time.sleep(.12)
    assert audio[0]>2 and audio[2].lower()=="audio/opus",audio
    assert video[1]>0 and video[2].lower()=="video/h264",video
    viewer.evaluate("window.testCapture=pc.getSenders().find(s=>s.track?.kind==='audio').track")
    assert not command(viewer,"microphone",{"enabled":False})
    assert viewer.evaluate("testCapture.readyState==='ended'")
    for page in [viewer,host]:
        command(page,"close")
        assert page.evaluate("pc.connectionState==='closed'")
    print(f"rtc.html passed DTLS fingerprint, control/motion/file/directory/gamepad/terminal fixture channels, "
          f"{video[1]} decoded H.264 frames and {audio[0]} negotiated Opus packets")

def run(chrome):
    server = ThreadingHTTPServer(("127.0.0.1", 0), PageHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    origin = f"http://127.0.0.1:{server.server_port}/"
    try:
        with sync_playwright() as playwright:
            browser = playwright.chromium.launch(executable_path=chrome, headless=True,
                args=["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream"])
            context = browser.new_context()
            viewer, host = context.new_page(), context.new_page()
            for page, role in [(viewer, False), (host, True)]:
                page.goto(origin)
                page.evaluate("role=>setup(role)", role)
            offer = viewer.evaluate("local()")
            assert "\r\na=x-rd-mic:1\r\n" in offer
            host.evaluate("sdp=>remote(sdp)", offer)
            answer = host.evaluate("local()")
            assert "\r\na=x-rd-mic:1\r\n" in answer
            viewer.evaluate("sdp=>remote(sdp)", answer)
            for page in [viewer, host]:
                page.wait_for_function("pc.connectionState==='connected'", timeout=12000)
                page.evaluate("mobileAudio.activate(pc)")
            assert viewer.evaluate("mobileAudio.available(pc)")
            assert not host.evaluate("mobileAudio.available(pc)")
            assert viewer.evaluate("pc.getSenders()[0].track===null")
            assert host.evaluate("mobileAudio.playable(pc,pc.getReceivers()[0].track)")
            assert viewer.evaluate("mobileAudio.set(pc,true)")
            deadline = time.monotonic() + 12
            count = host.evaluate("packets()")
            while count <= 2 and time.monotonic() < deadline:
                time.sleep(.1)
                count = host.evaluate("packets()")
            assert count > 2, f"host only received {count} Opus packets"
            viewer.evaluate("window.captured=pc.getSenders()[0].track")
            assert not viewer.evaluate("mobileAudio.set(pc,false)")
            assert viewer.evaluate("captured.readyState==='ended' && pc.getSenders()[0].track===null")
            for page in [viewer, host]:
                page.evaluate("mobileAudio.close();pc.close();")
            print(f"Opus uplink passed, {count} packets received; source stopped and detached")
            test_workspace(context,origin)
            browser.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chrome", required=True)
    run(parser.parse_args().chrome)
