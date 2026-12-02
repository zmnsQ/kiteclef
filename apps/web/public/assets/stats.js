// Read only the selected transport and the video receiver for this connection.
const number = (x) => (Number.isFinite(x) && x >= 0 ? x : null);
export function pathOf(local, remote) {
  const types = [local?.candidateType, remote?.candidateType];
  if (types.includes("relay")) return "relay";
  if (types.some((t) => !["host", "srflx", "prflx"].includes(t))) return null;
  return types.every((t) => t === "host") ? "lan" : "p2p";
}
export function readStats(report, previous, telemetry) {
  const all = Array.from(report.values());
  const video = all.find(
    (s) =>
      s.type === "inbound-rtp" &&
      (s.kind ?? s.mediaType) === "video" &&
      !s.isRemote,
  );
  const transport =
    report.get(video?.transportId) ??
    all.find((s) => s.type === "transport" && s.selectedCandidatePairId);
  const nominated = all.filter(
    (s) =>
      s.type === "candidate-pair" &&
      s.state === "succeeded" &&
      (s.selected || s.nominated) &&
      (!transport || !s.transportId || s.transportId === transport.id),
  );
  const pair =
    report.get(transport?.selectedCandidatePairId) ??
    (nominated.length === 1 ? nominated[0] : null);
  const prior = previous?.id === video?.id ? previous : null;
  const elapsed =
    video && prior ? (video.timestamp - prior.timestamp) / 1000 : 0;
  const decoded = video?.framesDecoded - prior?.framesDecoded;
  const localFps =
    video?.framesDecoded > 0 ? number(video.framesPerSecond) : null;
  return {
    sample: video,
    path: pathOf(
      report.get(pair?.localCandidateId),
      report.get(pair?.remoteCandidateId),
    ),
    encode_ms: number(telemetry?.encode_ms),
    network_ms:
      pair &&
      pair.responsesReceived !== 0 &&
      number(pair.currentRoundTripTime) !== null
        ? pair.currentRoundTripTime * 1000
        : null,
    decode_ms:
      video?.framesDecoded > 0 && number(video.totalDecodeTime) !== null
        ? (video.totalDecodeTime * 1000) / video.framesDecoded
        : null,
    fps:
      localFps ??
      (elapsed > 0 && video.framesDecoded > 0
        ? number(decoded / elapsed)
        : null) ??
      number(telemetry?.fps),
    width: number(video?.frameWidth) ?? number(telemetry?.width),
    height: number(video?.frameHeight) ?? number(telemetry?.height),
  };
}
