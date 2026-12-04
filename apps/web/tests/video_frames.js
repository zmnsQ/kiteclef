// Evaluated in an isolated browser page by browser.py. Both RTP and SCTP use
// real peer connections; the sender initially has no video source.
async ({ zeroFrames, fallback }) => {
  const {Session, fingerprint} = await import("/assets/session.js");
  const {identityFor, id, hashBytes, sign} = await import("/assets/identity.js");
  const wait = (ms) => new Promise(resolve => setTimeout(resolve, ms));
  const until = async (predicate) => {
    for (let n = 0; n < 500; n++) {
      if (await predicate()) return;
      await wait(40);
    }
    throw Error("Timed out waiting for " + predicate + " " + JSON.stringify([viewer.connectionState, host.connectionState, viewer.localDescription?.sdp.match(/^a=candidate:.*$/gm), host.localDescription?.sdp.match(/^a=candidate:.*$/gm), ended]));
  };
  const account = id(), identity = await identityFor(account), hostId = await identityFor(id());
  const video = document.createElement("video");
  Object.assign(video, {muted: true, autoplay: true, playsInline: true});
  if (fallback) video.requestVideoFrameCallback = undefined;
  document.body.append(video);
  const messages = [], active = [], ended = [], confirms = [];
  const session = new Session(
    {identity, tokens: {account_id: account}}, {request: async f => messages.push(f)},
    {account_id: account, device_id: hostId.id, public_key: hostId.publicKey, key_version: 1},
    video, {stage() {}, stats() {}, active: () => active.push(video.videoWidth), end: (...args) => ended.push(args)},
  );
  const viewer = session.pc = new RTCPeerConnection({bundlePolicy: "max-bundle"}), host = new RTCPeerConnection({bundlePolicy: "max-bundle"});
  let painting, track;
  try {
    // Shorten just the production invitation/first-frame deadline for the zero-frame test.
    const timeout = window.setTimeout;
    if (zeroFrames) window.setTimeout = (fn, ms, ...args) => timeout(fn, ms === 65000 ? 15000 : ms, ...args);
    try { await session.start(); } finally { window.setTimeout = timeout; }
    // Use a signed acceptance; the test negotiates its paired transports below.
    session.offer = async () => {};
    const accept = {v: 1, id: id(), sid: session.sid, generation: 1, key_version: 1,
      from: hostId.id, to: identity.id, type: "session.accept", payload: {
        invite_hash: session.inviteHash, mode: "builtin.rtc", granted: ["view"],
        expires_at: new Date(Date.now() + 120000).toISOString().replace(/\.\d{3}Z$/, "Z"),
      }};
    session.receive({...accept, sig: await sign(hostId, "signal", accept)});
    await session.inbound;
    if (!session.acceptHash) throw Error("Signed acceptance not applied");
    const offered = messages[0].payload.formats;

    viewer.ontrack = e => session.stream.addTrack(e.track);
    viewer.addTransceiver("video", {direction: "recvonly"});
    let ctrl, seq = 0;
    const send = (type, payload) => {
      const f = {v: 1, sid: session.sid, id: id(), generation: 1, seq: ++seq, type, payload};
      ctrl.send(JSON.stringify(f));
      return f.id;
    };
    host.ondatachannel = ({channel}) => {
      if (channel.label !== "rd.ctrl.v1") return;
      ctrl = channel;
      ctrl.onmessage = ({data}) => {
        const f = JSON.parse(data);
        if (f.type === "session.ready") send("session.ready", {answer_hash: session.answerHash});
        if (f.type === "media.confirm") confirms.push(f.payload.select_id);
      };
    };
    for (const label of ["rd.ctrl.v1", "rd.motion.v1", "rd.file.v1"]) {
      const channel = viewer.createDataChannel(label);
      session.channels.set(label, channel);
      if (label === "rd.ctrl.v1") channel.onmessage = ({data}) => session.data(data);
    }
    await viewer.setLocalDescription(await viewer.createOffer());
    await until(() => viewer.iceGatheringState === "complete");
    await host.setRemoteDescription(viewer.localDescription);
    const transceiver = host.getTransceivers()[0];
    transceiver.direction = "sendonly";
    const sender = transceiver.sender;
    await host.setLocalDescription(await host.createAnswer());
    await until(() => host.iceGatheringState === "complete");
    session.remoteFP = fingerprint(host.localDescription.sdp);
    session.answerHash = await hashBytes(new TextEncoder().encode(host.localDescription.sdp));
    await viewer.setRemoteDescription(host.localDescription);
    await until(() => [...session.channels.values()].every(c => c.readyState === "open"));
    await session.secure();
    await until(() => session.peerReady);
    const first = send("media.select", {format: offered[0]});
    await until(() => confirms.length === 1);
    const decoded = async () => [...(await viewer.getStats()).values()]
      .filter(s => s.type === "inbound-rtp" && s.kind === "video")
      .reduce((n, s) => n + (s.framesDecoded || 0), 0);
    if (session.active || await decoded() || confirms[0] !== first) throw Error("False first frame");
    if (zeroFrames) {
      await until(() => ended.length && messages.some(f => f.type === "session.close"));
      if (ended[0][1] !== "transport" || !ended[0][0].includes("首帧") ||
          active.length || messages.at(-1).payload.reason !== "transport") throw Error("Incorrect zero-frame close");
      return {decoded: 0, close: "transport"};
    }
    const canvas = document.createElement("canvas");
    canvas.width = 320; canvas.height = 180;
    const context = canvas.getContext("2d");
    let n = 0;
    painting = setInterval(() => {
      context.fillStyle = n++ % 2 ? "red" : "blue";
      context.fillRect(0, 0, 320, 180);
    }, 40);
    track = canvas.captureStream(25).getVideoTracks()[0];
    await sender.replaceTrack(track);
    await until(() => session.active);
    const beforeOffline = await decoded();
    session.presence({device_id: hostId.id, state: "offline"});
    await session.inbound;
    await until(async () => await decoded() > beforeOffline);
    const second = send("media.select", {format: offered.at(-1)});
    await until(() => confirms.length === 2);
    const count = await decoded();
    if (confirms[1] !== second || !count || ended.length || active.length !== 1 || active[0] !== 320)
      throw Error("Reselection interrupted real video");
    return {decoded: count, width: active[0], confirms: confirms.length, fallback};
  } finally {
    clearInterval(painting);
    track?.stop();
    session.end();
    host.close();
    video.remove();
  }
}
