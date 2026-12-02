# rd-mic

The caller opens a microphone after the user enables microphone sharing. `Microphone::open_default()` starts CPAL capture and dropping the object closes the device. Read with `PcmSource::read(timeout)`. CPAL uses the device’s default sample format, downmixes interleaved channels, and resamples to 48 kHz mono. Its queue holds up to three 20 ms frames. `dropped_frames()` counts overload drops. A native capture adapter can supply its own `[i16; 960]` directly to the encoder.

Create one `Sender` and `Receiver` per stream. Pass microphone PCM to `Sender::encode` and send the resulting packet over the paired session. Use `Encoded::levels` for the normalized RMS and peak meter. `Controls` provides mute, voice-band high-pass and expansion for low-level background noise, and gain from −60 to +24 dB. Muted packets contain only a header and decode to exactly 960 zero samples. Transitions clear codec and filter history.

Each `rd.mic.v1` datagram begins with tag 0x10 for mono Opus or 0x11 for silence and a big-endian u32 sequence. An audio payload contains one 20 ms Opus packet. The default encoder is libopus in VoIP mode at 32 kbps. `Receiver::decode` yields one PCM frame for the playout sink, drops stale and duplicate sequences, and advances decoder history across short gaps. The caller schedules playout.

Run `cargo test --manifest-path crates/mic/Cargo.toml` to check real libopus encode/decode, resampling, mute transitions, rejection of malformed packets and meter behavior without opening a microphone. Linux builds require ALSA development files. Apple capture requires the application's microphone usage description and recording permission. The application's platform packaging must include the libopus runtime if linked dynamically.

### Desktop session

Both endpoints start disabled. The Viewer chooses a local input and the Host chooses a local output. Both must explicitly enable the uplink within a signed session granting audio. The Host can select an existing virtual audio cable for use by another app. The node never installs a virtual microphone or changes a system default. Empty and ambiguous Host output names are rejected. Closing the session or turning off either endpoint releases the streams.

Use `mic.devices` to enumerate local devices. `mic.configure {device, gain_db?, noise_gate?, muted?}` saves a local choice for this session while disabled. `mic.set {enabled,...}` gives or withdraws consent. `mic.status` includes `enabled`, `peer_enabled`, `active`, `device`, `level` (normalized RMS), `peak`, and `frames`. The node emits only these statistics on its local control bridge. The UI requests macOS microphone access when the Viewer explicitly enables sharing.

The session wrapper prepends the sender and receiver consent epochs (two big-endian u64s) to each encoded frame. It sends these datagrams over the unordered, zero-retransmission SCTP channel in the authenticated DTLS connection. The receiver checks both epochs. The local playout buffer holds at most 80 ms and resamples to the selected device’s native format.
