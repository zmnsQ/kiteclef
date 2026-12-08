# usbipd-mac integration

This directory vendors [`beriberikix/usbipd-mac`](https://github.com/beriberikix/usbipd-mac)
at upstream commit `1c2ab4594653db5859d6773bdd010303a641e98e`. The upstream MIT
license is preserved in `LICENSE`.

Kiteclef changes:

- Pin the `NWListener` local endpoint to IPv4 loopback (`127.0.0.1`) so the
  unauthenticated USB/IP server is reachable only from the same Mac.
- Allow state/config files to use `USBIPD_STATE_DIR`, keeping the bound-device
  list and local control socket in Kiteclef Application Support.
- Stop and remove the local control socket during SIGTERM shutdown; only the
  process that created the socket path may remove it. A live socket is never
  unlinked, and a stale socket is reclaimed only after a refused connection.
- Fail daemon startup if the local control socket cannot start, and stop the TCP
  listener on that failure so USB/IP cannot remain partially initialized.
- Refuse to adopt an existing TCP/3240 listener. A conflict leaves that process
  and its socket intact; shutdown only reclaims resources created by this helper.
- Add tests for loopback binding, active/stale socket handling, and cleanup.

`macos/bundle_nodes.sh` builds a Release `usbipd` for each requested macOS
architecture, merges the slices, and embeds it in `Kiteclef.app/Contents/Helpers`
beside the Rust node helpers. It also copies the upstream MIT license to
`Contents/Resources/usbipd-mac-LICENSE`. Xcode code-signs the embedded helper with
the app's active signing identity. No driver extension or system-wide daemon is
installed.

The helper listens only on `127.0.0.1:3240`; the node's authenticated USB data
stream is the only supported path to remote devices. Device sharing remains an
explicit per-device `bind` action. The helper does not detach or claim an
interface when it starts.
