# Android projection JPEG extension

A signed `view` grant, an Android Host actively sharing via user-approved MediaProjection, and a desktop Viewer are required. Both endpoints must list `rd.projection.jpeg.v1` in their authenticated `session.ready.extensions` bound to the current signed answer hash. Older endpoints continue using RTP. An Android projection offer uses H.264 constrained baseline level 3.1 with packetization mode 1.

After DTLS fingerprint verification and the accepted `media.select` / `media.confirm` exchange, the Viewer opens a reliable ordered SCTP DataChannel named `rd.projection.jpeg.v1`, with an empty protocol string. Frame and control messages below are separate SCTP messages.

| Sender | Message | Meaning |
| --- | --- | --- |
| Host | UTF-8 `start` | H.264 encoding failed and this session's MediaProjection consent remains active. |
| Viewer | UTF-8 `ok` | JPEG owns this session's video output. |
| Viewer | UTF-8 `rtp-active` | The regular video track already delivered a complete keyframe. Continue RTP. |
| Host | Binary `u32be(sequence) + JPEG` | First sequence is 1. Increment by exactly one for each subsequent frame. |
| Viewer | UTF-8 `ack:<decimal sequence>` | Validated image reached the local preview queue. This acknowledges delivery to the queue, not screen presentation. |

One frame may be outstanding. Until its matching acknowledgement arrives, the Host keeps only its newest local projection image. Maximum 4 frames/s, 49,152 JPEG bytes per image, 1,280 pixels per axis and 921,600 pixels total, including portrait. The Host should reduce JPEG quality or dimensions to fit. Send ordinary complete baseline JPEGs with SOI and EOI markers. The 4-byte sequence is outside the JPEG byte budget. The Viewer bounds dimensions before decoding and caps the preview delivery rate. It expects the first frame within 8 seconds of accepting the fallback.

The stream is unidirectional. Android capture stops on consent revocation, session expiry, disconnect or Host stop, and the session closes. Closing a live fallback channel ends its video session. Native RTP video and JPEG cannot own the screen at the same time. Audio and previously granted controls keep their existing channels. Sessions lacking view, capability-only sessions, other platforms and old ready messages do not authorize this extension.
