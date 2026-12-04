# rd-gamepad

Use one reliable ordered `rd.gamepad.v1` data channel per paired session. Keep one `PhysicalSlots` at the capturing endpoint and one `RemotePads<S: PadSink>` at the receiving endpoint. The desktop Viewer sends physical state and the Host sends feedback.

Pass snapshots to `PhysicalSlots::sample(slot, Some(state), now)` at a regular heartbeat and send each returned `Frame::encode()` result in order. Pass `None` when the controller is unplugged. On the host, call `RemotePads::receive` for incoming messages and `tick` with a monotonic duration and the chosen connection timeout. On session closure call `disconnect` to observe any cleanup error. Drop also attempts neutralization and device removal.

The wire header contains a tag byte, slot (0–3), big-endian u32 generation and big-endian u32 sequence. Connect (0x10) and disconnect (0x12) have no body. State (0x11) adds a big-endian u16 button mask, four big-endian i16 X/Y axes, two u8 triggers and a u8 direction pad. Up/right axes are positive. The host wraps driver feedback with `RemotePads::feedback_frame` and sends rumble (0x13) with the active generation, an independent sequence and three big-endian u16 fields (left, right, duration in ms). Pass returning frames to `PhysicalSlots::feedback` and apply the resulting motor command. A zero duration stops the motors.

| Platform | Physical input and feedback | Host output |
| --- | --- | --- |
| Windows | Windows.Gaming.Input pairs RawGameController product identity with the same Gamepad reading/vibration source. XInput is a fallback when WinRT exposes no devices. | `windows::ViGEmSink::open` takes the absolute path of the packaged ViGEm sidecar. `RemotePads::sink_mut().feedback()` returns coalesced feedback for each slot. Requires installed ViGEmBus. |
| macOS | `macos::PhysicalPad::connected/sample/rumble` on the app event loop uses GameController and Core Haptics. Haptics use separate handle localities when supported, otherwise a shared actuator. | IOKit creates a virtual HID pad on builds provisioned with Apple’s managed virtual-HID entitlement. Availability is checked before activation. This generic HID descriptor provides input only. |
| Linux | `linux::PhysicalPad::devices/open/sample/rumble` uses evdev gamepad events and FF_RUMBLE. | `linux::VirtualSlots` registers uinput pads and returns force feedback through `feedback(slot)`. Requires access to the chosen input device and /dev/uinput. |

Face button constants use physical positions across Xbox and PlayStation layouts. The direction pad follows XInput bits (up 1, down 2, left 4, right 8). Opposing directions cancel at capture. Guide is represented in the wire mask when the physical API exposes it. The Linux mapping follows the [kernel gamepad specification](https://docs.kernel.org/input/gamepad.html).

### Desktop session

On a signed same-account desktop session with `input`, upgraded endpoints auto-attach compatible controllers already present and detect hot-plug at 500 ms intervals. The Host controls this with `incoming.get/set {gamepad_auto: bool}`. Cross-account assistance, grants, and older endpoints use manual consent at both ends. Dedicated file, port, and application sessions do not negotiate the gamepad channel. Local stop and input revocation release affected slots, and restoring input alone does not restart sharing.

`gamepad.devices` reports each local controller's OS product name, local ID, stable session slot, and `family` (xbox, playstation, switch, generic). Raw controllers without a standard layout can be listed as `usable:false`. OS product IDs and device paths stay local. Manual `gamepad.configure {slots,bindings?}` and `gamepad.set {enabled,slots?,bindings?}` keep their existing meaning. The Host's `mapped[4]` flag is set only after successful submission to the local sink. An upgraded Viewer receives that acknowledgement; unavailable remote evidence is null. Source and sink state are carried as notifications/RPC `gamepad.status`, including `auto_attach`, `devices`, `sink_available`, and `mapped`.

The node prepends both consent epoch values (big-endian u64) to each frame on a single ordered reliable SCTP channel within DTLS. State changes are polled every 8 ms and the Viewer sends a snapshot at least every 180 ms while connected. After 650 ms without state updates the Host removes the slot. Turning off the feature, disconnecting, or revoking input neutralizes and removes the virtual pads and stops physical vibration. Reopening input requires new local consent at both endpoints. Windows Host requires the packaged helper and installed ViGEmBus. Linux Host requires a writable uinput device.

The Flutter full-stack test enables the deterministic, hardware-free endpoints using a node compiled with the `interop-tests` feature and an explicit `RD_AVINPUT_FIXTURE=1`. These endpoints use real transport, input state/feedback frames and Opus; no physical device is opened.
