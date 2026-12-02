# rd-gamepad

Use one reliable ordered `rd.gamepad.v1` data channel per paired session. Keep one `PhysicalSlots` at the capturing endpoint and one `RemotePads<S: PadSink>` at the receiving endpoint. Both peers can open their own channel when they need to capture simultaneously.

Pass snapshots to `PhysicalSlots::sample(slot, Some(state), now)` at a regular heartbeat and send each returned `Frame::encode()` result in order. Pass `None` when the controller is unplugged. On the host, call `RemotePads::receive` for incoming messages and `tick` with a monotonic duration and the chosen connection timeout. On session closure call `disconnect` to observe any cleanup error. Drop also attempts neutralization and device removal.

The wire header contains a tag byte, slot (0–3), big-endian u32 generation and big-endian u32 sequence. Connect (0x10) and disconnect (0x12) have no body. State (0x11) adds a big-endian u16 button mask, four big-endian i16 X/Y axes, two u8 triggers and a u8 direction pad. Up/right axes are positive. The host wraps driver feedback with `RemotePads::feedback_frame` and sends rumble (0x13) with the active generation, an independent sequence and three big-endian u16 fields (left, right, duration in ms). Pass returning frames to `PhysicalSlots::feedback` and apply the resulting motor command. A zero duration stops the motors.

| Platform | Physical input and feedback | Host output |
| --- | --- | --- |
| Windows | `windows::XInput::sample/rumble/tick` using xinput1_4 | `windows::ViGEmSink::open` takes the absolute path of the packaged ViGEm sidecar. `RemotePads::sink_mut().feedback()` returns coalesced feedback for each slot. Requires installed ViGEmBus. |
| macOS | `macos::PhysicalPad::connected/sample/rumble` on the app event loop uses GameController and Core Haptics. Haptics use separate handle localities when supported, otherwise a shared actuator. | This module provides physical capture. A system-wide virtual-device driver must implement `PadSink` separately. |
| Linux | `linux::PhysicalPad::devices/open/sample/rumble` uses evdev gamepad events and FF_RUMBLE. | `linux::VirtualSlots` registers uinput pads and returns force feedback through `feedback(slot)`. Requires access to the chosen input device and /dev/uinput. |

Face button constants use physical positions across Xbox and PlayStation layouts. The direction pad follows XInput bits (up 1, down 2, left 4, right 8). Opposing directions cancel at capture. Guide is represented in the wire mask when the physical API exposes it. The Linux mapping follows the [kernel gamepad specification](https://docs.kernel.org/input/gamepad.html).

### Desktop session

The Viewer selects physical controllers. The Host selects independently permitted slots. Each endpoint explicitly enables sharing for the current session, which must already grant input. Up to four slots can be selected. A controller which disappears is released. A newly attached controller requires selection. Windows identifies controllers by their XInput user index. macOS uses the lifetime of the connected GCController. Linux identifies selected evdev device nodes.

`gamepad.devices` returns a local device name, ID, and slot for Viewers, or driver availability for Hosts. `gamepad.configure {slots,bindings?}` saves local selections while disabled. A Viewer can supply `bindings` as a map from decimal slot to matching local device ID to reject hotplug races. Use `gamepad.set {enabled,slots?,bindings?}` to change consent and `gamepad.status` to query enabled, peer_enabled, active, connected slots, accepted state frame count, and return-channel rumble count.

The node prepends both consent epoch values (big-endian u64) to each frame on a single ordered reliable SCTP channel within DTLS. State changes are polled every 8 ms and the Viewer sends a snapshot at least every 180 ms while connected. After 650 ms without state updates the Host removes the slot. Turning off the feature, disconnecting, or revoking input neutralizes and removes the virtual pads and stops physical vibration. Reopening input requires new local consent at both endpoints. macOS currently supports the Viewer role for controllers. Windows Host requires the packaged helper and installed ViGEmBus. Linux Host requires a writable uinput device.

The Flutter full-stack test enables the deterministic, hardware-free endpoints using a node compiled with the `interop-tests` feature and an explicit `RD_AVINPUT_FIXTURE=1`. These endpoints use real transport, input state/feedback frames and Opus; no physical device is opened.
