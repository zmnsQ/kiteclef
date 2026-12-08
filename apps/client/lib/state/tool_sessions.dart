part of 'desk_controller.dart';

/// A device workspace on the owner's authenticated node. It owns its session
/// state and subscriptions to UI changes, never the transport or credentials.
class _ToolDesk extends DeskController {
  _ToolDesk(this.owner, this.boundPeer, this.kind)
    : super(initial: owner.config);
  final DeskController owner;
  final String boundPeer, kind;
  bool get isViewerWorkspace => kind == DeskController._viewerKind;

  void syncOwner() {
    identity = owner.identity;
    devices = owner.devices;
    sameAccountApproval = owner.sameAccountApproval;
    _incoming = owner._incoming;
    _incomingIntent = owner._incomingIntent;
    accountCapabilities = owner.accountCapabilities;
    supportsAccountCapabilities = owner.supportsAccountCapabilities;
    autoScopes = owner.autoScopes;
  }

  @override
  String? paired(String device) => owner.paired(device);

  @override
  DeskController deviceTool(String peer, String capability) {
    // The owner routes RPC events by SID. A nested tool under a viewer would
    // not be registered with it, and must never establish a new transport.
    if (_disposed ||
        !isViewerWorkspace ||
        peer != boundPeer ||
        owner._tools[(boundPeer, kind)] != this) {
      throw const RpcFailure('FORBIDDEN', '工作区与设备或会话用途不匹配');
    }
    return owner.deviceTool(peer, capability);
  }

  @override
  void _claimPending(String id) => owner._claimPending(id);

  @override
  void _rememberClosed(String id) {
    super._rememberClosed(id);
    owner._rememberClosed(id);
  }

  @override
  void alert(String msg, {NoticeKind kind = NoticeKind.info}) {
    if (!_disposed && !owner._disposed) {
      owner.notices.add(DeskNotice(msg, kind: kind, sessionId: sid));
    }
  }

  @override
  void changed() {
    super.changed();
    if (!_disposed && owner._tools[(boundPeer, kind)] == this) owner.changed();
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (_disposed ||
        !owner.signedIn ||
        owner._tools[(boundPeer, kind)] != this) {
      throw const RpcFailure('CLOSED', '工作区已结束');
    }
    if (method == 'connect' || method == 'approve') {
      if (params['peer_id'] != boundPeer ||
          (isViewerWorkspace
              ? method != 'connect' ||
                    params['capability'] != null ||
                    params['preview_only'] != true
              : params['capability'] != kind)) {
        throw const RpcFailure('FORBIDDEN', '工作区与设备或会话用途不匹配');
      }
    } else if (params['sid'] != null &&
        params['sid'] != sid &&
        params['sid'] != invite?['sid']) {
      // During rejection of an invalid auto-grant the invitation has not
      // entered this workspace, and the native node has already bound its sid.
      if (method != 'disconnect' || !_closedSids.contains(params['sid'])) {
        throw const RpcFailure('STALE_GENERATION', '工具会话已变更');
      }
    }
    return owner.call(method, params);
  }
}
