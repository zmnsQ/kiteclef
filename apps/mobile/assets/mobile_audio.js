/* The viewer's outbound RTP is microphone audio. The reciprocal host sender is
 * reserved for system playback. No capture device is opened during negotiation. */
(() => {
  'use strict';
  const marker = 'a=x-rd-mic:1';
  let state;

  function describe(sdp) {
    const parts = String(sdp || '').split(/(?=^m=)/m);
    const header = parts.shift().split(/\r?\n/);
    const audio = parts.filter(part => part.startsWith('m=audio '));
    if (audio.length !== 1) return {};
    const lines = audio[0].split(/\r?\n/);
    const [ , port, , ...formats] = lines[0].split(/\s+/);
    if (port === '0' && !lines.includes('a=bundle-only')) return {};
    const mids = lines.filter(line => line.startsWith('a=mid:'));
    if (mids.length !== 1) return {};
    const opus = lines.some(line => {
      const entry = /^a=rtpmap:(\d+) opus\/48000(?:\/2)?$/i.exec(line);
      return entry && formats.includes(entry[1]);
    });
    const direction = lines.find(line => /^a=(sendrecv|sendonly|recvonly|inactive)$/.test(line)) ||
      header.find(line => /^a=(sendrecv|sendonly|recvonly|inactive)$/.test(line)) || 'a=sendrecv';
    return { marked: header.filter(line => line === marker).length === 1, opus,
      mid: mids[0].slice(6), sends: direction === 'a=sendrecv' || direction === 'a=sendonly',
      receives: direction === 'a=sendrecv' || direction === 'a=recvonly' };
  }
  const canCapture = () => window.isSecureContext === true &&
    typeof navigator.mediaDevices?.getUserMedia === 'function';
  const audioLane = pc => {
    const matches = pc.getTransceivers().filter(t => t.receiver.track.kind === 'audio' && !t.stopped);
    return matches.length === 1 ? matches[0] : null;
  };

  function prepare(pc, host, allowAudio) {
    if (!state || state.pc !== pc) {
      close();
      state = {pc, host: !!host, allowed: !!allowAudio, epoch: 0, activated: false};
    }
    if (state.host !== !!host || state.allowed !== !!allowAudio) {
      throw Error('音频授权已更改，请重新建立会话');
    }
    if (!state.allowed) return;
    const tx = audioLane(pc);
    if (!tx) return;
    if (!host) {
      // Retain ordinary downstream playback with a legacy sendonly host.
      tx.direction = canCapture() ? 'sendrecv' : 'recvonly';
    } else if (state.remote?.marked && state.remote.opus && state.remote.sends &&
        tx.mid === state.remote.mid) {
      // Never substitute the host microphone for the host's system audio.
      tx.direction = tx.sender.track ? 'sendrecv' : 'recvonly';
    } else {
      tx.direction = tx.sender.track ? 'sendonly' : 'inactive';
    }
  }

  // Called only with the exact remote envelope's verified signed SDP. Browsers
  // may normalize away an unknown session attribute in pc.remoteDescription.
  function bindRemote(pc, signedSdp) {
    if (state?.pc !== pc) return;
    state.remote = describe(signedSdp);
  }
  function signLocal(pc, rawSdp) {
    if (state?.pc !== pc) return rawSdp;
    const local = describe(rawSdp);
    const optIn = state.allowed && local.opus && (state.host ?
      local.receives && state.remote?.marked && state.remote.sends && local.mid === state.remote.mid :
      local.sends && canCapture());
    let signed = rawSdp;
    if (optIn && !local.marked) {
      const eol = rawSdp.includes('\r\n') ? '\r\n' : '\n';
      signed = rawSdp.replace(/^m=/m, marker + eol + 'm=');
    }
    state.local = describe(signed);
    return signed;
  }

  // activate follows signed answer binding and DTLS certificate verification.
  function activate(pc) {
    if (state?.pc === pc) state.activated = true;
  }
  function agreed(pc) {
    if (state?.pc !== pc || !state.activated || !state.allowed || pc.signalingState !== 'stable' ||
        ['closed','failed','disconnected'].includes(pc.connectionState)) return false;
    const {local,remote,host} = state;
    const tx = audioLane(pc);
    if (!tx || !local?.marked || !remote?.marked || !local.opus || !remote.opus ||
        !local.mid || local.mid !== remote.mid || tx.mid !== local.mid) return false;
    return host ? remote.sends && local.receives &&
      ['recvonly','sendrecv'].includes(tx.currentDirection) :
      local.sends && remote.receives && ['sendonly','sendrecv'].includes(tx.currentDirection);
  }

  function available(pc) {
    return agreed(pc) && !state.host && canCapture();
  }
  function playable(pc, track) {
    if (state?.pc !== pc || !state.activated) return false;
    if (track.kind !== 'audio') return true;
    if (!state.allowed || audioLane(pc)?.receiver.track !== track) return false;
    // The viewer can receive system playback independently of microphone opt-in.
    if (!state.host) return ['recvonly','sendrecv'].includes(audioLane(pc).currentDirection);
    return agreed(pc);
  }
  function stopLocal(s) {
    if (!s.track) return;
    s.track.onended = null;
    s.track.enabled = false;
    s.track.stop();
    s.track = null;
  }
  function notifyOff() {
    window.dispatchEvent(new Event('rd-microphone-off'));
  }
  async function set(pc, enabled) {
    const s = state;
    if (!s || s.pc !== pc) {
      if (enabled) throw Error('媒体会话未连接');
      return false;
    }
    if (s.host && enabled) throw Error('此端接收对方的麦克风');
    const tx = audioLane(pc);
    const version = ++s.epoch;
    if (!enabled) {
      // A host sender belongs to system audio. Never detach it here.
      if (s.host) return false;
      s.acquiring = null;
      stopLocal(s);
      if (tx?.sender.track) await tx.sender.replaceTrack(null);
      return false;
    }
    if (!available(pc)) throw Error('对端未协商麦克风上行');
    if (document.hidden) throw Error('请在前台打开麦克风');
    if (s.track?.readyState === 'live' && s.track.enabled) return true;
    let stream;
    s.acquiring = version;
    try {
      stream = await navigator.mediaDevices.getUserMedia({
        video:false, audio:{echoCancellation:true, noiseSuppression:true, channelCount:{ideal:1}},
      });
    } finally {
      if (s.acquiring === version) s.acquiring = null;
    }
    const [track] = stream.getAudioTracks();
    for (const extra of stream.getTracks()) if (extra !== track) extra.stop();
    if (!track) throw Error('未取得麦克风音轨');
    track.enabled = false;
    if (version !== s.epoch || document.hidden || !available(pc)) { track.stop(); return false; }
    stopLocal(s);
    s.track = track;
    try {
      await tx.sender.replaceTrack(track);
      if (version !== s.epoch || document.hidden || s.track !== track || !available(pc)) {
        track.stop(); return false;
      }
      track.onended = () => {
        if (s.track === track) {
          void set(pc, false).catch(() => {});
          notifyOff();
        }
      };
      track.enabled = true;
      return true;
    } catch (error) {
      if (s.track === track) stopLocal(s); else track.stop();
      throw error;
    }
  }
  function close() {
    const s = state;
    state = null;
    if (!s) return;
    s.epoch++;
    stopLocal(s);
  }
  document.addEventListener('visibilitychange', () => {
    const s = state;
    if (document.hidden && (s?.track || s?.acquiring != null)) {
      void set(s.pc, false).catch(() => {});
      notifyOff();
    }
  });
  window.addEventListener('pagehide', close);
  window.mobileAudio = Object.freeze({prepare,bindRemote,signLocal,activate,available,playable,set,close});
})();
