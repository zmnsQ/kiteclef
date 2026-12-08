import '../rpc/native_media.dart';
import 'device_names.dart';
import 'desk_notice.dart';
import 'session_diagnostics.dart';

export 'desk_notice.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../rpc/node_rpc_client.dart';

part 'tool_sessions.dart';

typedef NodeStarter = Future<NodeTransport> Function(NodeConfig);
// Current Android MediaProjection and iOS ReplayKit hosts publish video only.
bool isMobileShareHost(String? platform) =>
    platform == 'android' || platform == 'ios';

const allScopes = [
  'view',
  'audio',
  'input',
  'clipboard.read',
  'clipboard.write',
  'file.read',
  'file.write',
];
const requestableScopes = [...allScopes, 'terminal', 'seamless', 'ports'];
const capabilityLabels = {
  'files': '文件传输',
  'ports': '端口映射',
  'seamless': '融合桌面',
  'terminal': '远程终端',
  'usb': '外设与 USB/IP',
};
const capabilityScopes = <String, Set<String>>{
  'files': {'file.read', 'file.write'},
  'ports': {'ports'},
  'terminal': {'terminal'},
  // Ask for optional input, but let the host's existing authorization decide.
  // The dedicated session still only exposes the window protocol.
  'seamless': {'seamless', 'input'},
  'usb': {'usb'},
};
const scopeNames = {
  'usb': '外设与 USB/IP',
  'ports': '端口映射',
  'terminal': '远程终端',
  'seamless': '融合桌面',
  'view': '画面',
  'audio': '声音',
  'input': '键盘与鼠标',
  'clipboard.read': '读取被控端剪贴板',
  'clipboard.write': '写入被控端剪贴板',
  'file.read': '从被控端接收文件',
  'file.write': '向被控端发送文件',
};

const _disconnectMessages = {
  'host_screen_permission': '被控端未开启屏幕录制权限，请在被控端授权后重试',
  'host_input_permission': '被控端未开启辅助功能权限，请在被控端授权后重试',
  'ice_failed': '无法建立点对点连接，请检查网络环境或稍后重试',
  'media_capture_failed': '被控端屏幕采集启动失败，请检查显示器或重试',
  'format_mismatch': '两端未协商出兼容的视频格式',
  'unsupported': '被控端缺少必要权限或采集条件，请检查被控端屏幕录制与显示器设置',
  'user': '远程连接已结束',
  'peer offline': '对方设备已离线',
  'peer closed or declined': '对方已结束或拒绝连接',
  'occupied': '对方设备正在被另一台设备控制。当前连接未被断开。',
  'incoming disabled': '本机已关闭被控访问',
  'expired': '访问请求已过期',
  'transport': '网络连接已中断',
  'signaling closed': '网络连接已中断',
};

// A node may include internal diagnostics alongside a user-readable sentence.
final _singleLineProse = RegExp(
  r'^[\p{L}\p{N} ，。！？、；,.!?（）()’\x27-]+$',
  unicode: true,
);
final _internalDetail = RegExp(
  r'[\p{L}\d-]+\.[\p{L}\d-]+|[a-zA-Z0-9-]{24,}|\d{4,}|'
  r'token|secret|credential|authorization|bearer|cookie|password|passphrase|'
  r'private key|api key|令牌|密钥|密码|凭据|验证码',
  caseSensitive: false,
  unicode: true,
);

String _disconnectMessage(Obj event) {
  final reason = event['reason'];
  final message = reason is String
      ? _disconnectMessages[reason.trim().toLowerCase()]
      : null;
  if (message != null) return message;
  final detail = event['detail'];
  final diagnostic = [
    if (reason is String) reason,
    if (detail is String) detail,
  ].join(' ').toLowerCase();
  if (diagnostic.contains('screen capture') ||
      diagnostic.contains('screen permission') ||
      diagnostic.contains('screen recording permission')) {
    return _disconnectMessages['host_screen_permission']!;
  }
  if (diagnostic.contains('accessibility permission')) {
    return _disconnectMessages['host_input_permission']!;
  }
  if (diagnostic.contains('ice/dtls')) {
    return _disconnectMessages['ice_failed']!;
  }

  if (detail is String && detail.length <= 160) {
    final text = detail.trim();
    if ((text.contains(' ') || RegExp(r'[\u3400-\u9fff]').hasMatch(text)) &&
        _singleLineProse.hasMatch(text) &&
        !_internalDetail.hasMatch(text)) {
      return '远程连接已结束：$text';
    }
  }
  return '远程连接已结束';
}

class Preview {
  const Preview(this.sid, this.id, this.bytes, [this.width, this.height]);
  final int? width, height;
  final String sid;
  final int id;
  final Uint8List bytes;
}

enum VideoCodec {
  h264('H.264'),
  hevc('HEVC (H.265)');

  const VideoCodec(this.label);
  final String label;

  static VideoCodec? fromWire(Object? value) => switch (value) {
    'h264' => h264,
    'hevc' => hevc,
    _ => null,
  };
}

enum AccountRecovery { idle, checking, offline, expired }

class DeskController extends ChangeNotifier {
  DeskController({NodeStarter? starter, NodeConfig? initial})
    : start = starter ?? NodeRpcClient.start,
      config = initial ?? NodeConfig.local();
  final NodeStarter start;
  final NodeConfig config;
  final _tools = <(String, String), _ToolDesk>{};
  final _early = <String, List<NodeEvent>>{};
  static const _viewerKind = 'desktop-viewer-workspace';
  List<DeskController> get toolSessions => List.unmodifiable(
    _tools.values.where((desk) => desk.kind != _viewerKind),
  );
  List<DeskController> get viewerWorkspaces => List.unmodifiable(
    _tools.values.where((desk) => desk.kind == _viewerKind),
  );

  // The operating-system clipboard is shared by all views. Keep implicit
  // mirroring off whenever another peer's workspace is active; explicit
  // clipboard commands still target the selected signed session.
  bool get clipboardAutoIsolated {
    final root = this is _ToolDesk ? (this as _ToolDesk).owner : this;
    final live = [
      root,
      ...root.viewerWorkspaces,
    ].where((desk) => desk.ready || desk.connecting || desk.sid != null);
    return live.length <= 1;
  }

  /// Keep the primary native renderer where it is. Additional devices get
  /// independent, explicitly preview-only workspaces on the authenticated node.
  DeskController viewerWorkspace(String peer) {
    if (!signedIn || peer.isEmpty) {
      throw const RpcFailure('FORBIDDEN', '此账号无法打开远程会话');
    }
    if (isSessionHost || invite != null) {
      throw const RpcFailure('CONFLICT', '请先结束本机共享或处理访问请求');
    }
    final key = (peer, _viewerKind);
    if (_tools[key] case final existing?) {
      existing.syncOwner();
      return existing;
    }
    if ((!ready && !connecting && invite == null) || this.peer == peer) {
      return this;
    }
    final max = identity?['desktop_viewers_max'];
    if (max is! int || max <= 1) {
      throw const RpcFailure('CONFLICT', '当前节点不支持同时连接多台设备，请更新客户端');
    }
    final active =
        viewerWorkspaces.where((desk) => desk._hasVisit).length +
        (!isSessionHost && (ready || connecting) ? 1 : 0);
    if (active >= max.clamp(1, 4)) {
      throw const RpcFailure('CONFLICT', '远程会话已达上限，请先关闭一条连接');
    }
    // Keep dormant workspace instances bounded and isolate late callbacks by
    // identity rather than reviving a disposed controller.
    if (_tools.length >= 16) {
      final idle = _tools.entries.where((e) => !e.value._hasVisit).firstOrNull;
      if (idle == null) throw const RpcFailure('CONFLICT', '活动工作区已达上限');
      _tools.remove(idle.key)?.dispose();
    }
    return _tools.putIfAbsent(key, () => _ToolDesk(this, peer, _viewerKind))
      ..syncOwner();
  }

  DeskController deviceTool(String peer, String capability) {
    if (!signedIn ||
        peer.isEmpty ||
        !capabilityScopes.containsKey(capability)) {
      throw const RpcFailure('FORBIDDEN', '此账号无法打开设备工具');
    }
    final key = (peer, capability);
    if (!_tools.containsKey(key) && _tools.length >= 16) {
      final idle = _tools.entries.where((e) => !e.value._hasVisit).firstOrNull;
      if (idle == null) throw const RpcFailure('CONFLICT', '活动工具已达上限');
      _tools.remove(idle.key)?.dispose();
    }
    final tool = _tools.putIfAbsent(
      key,
      () => _ToolDesk(this, peer, capability),
    );
    tool.syncOwner();
    return tool;
  }

  void _clearTools() {
    _early.clear();
    final retired = _tools.values.toList();
    _tools.clear();
    for (final tool in retired) {
      tool._resetSession();
      tool.invite = null;
      tool.identity = null;
      tool.changed();
      tool.dispose();
    }
  }

  // The subscription on the authenticated node is unique. Bind early DTLS
  // notifications to their RPC's returned sid before updating any workspace.
  void _dispatch(NodeEvent e) {
    final id = e.data['sid'];
    if (id is! String) {
      _handle(e);
      return;
    }
    final kind = e.data['capability'], remote = e.data['peer_id'];
    if (e.method == 'session.invited' && kind is String) {
      if (signedIn &&
          e.data['same_account'] == true &&
          e.data['grant_id'] == null &&
          remote is String &&
          capabilityScopes.containsKey(kind)) {
        final tool = deviceTool(remote, kind);
        tool._handle(e);
      }
      return;
    }
    for (final tool in _tools.values) {
      if (tool.sid == id || tool.invite?['sid'] == id) {
        tool.syncOwner();
        tool._handle(e);
        return;
      }
    }
    if (id == sid || id == invite?['sid'] || e.method == 'session.invited') {
      _handle(e);
      return;
    }
    if (_closedSids.contains(id)) return;
    if ((connecting && sid == null ||
            _tools.values.any((t) => t.connecting && t.sid == null)) &&
        const {
          'dtls.verified',
          'session.ready',
          'session.closed',
          'session.permissions.changed',
          'engine',
          'session.display_capabilities',
        }.contains(e.method)) {
      if (_early.length == 16 && !_early.containsKey(id)) {
        _early.remove(_early.keys.first);
      }
      final batch = _early.putIfAbsent(id, () => []);
      if (batch.length < 20) batch.add(e);
      return;
    }
    // No session owns this id. Only pre-invite diagnostics are actionable.
    if (e.method == 'session.incoming_failed') _handle(e);
  }

  void _claimPending(String id) {
    for (final e in _early.remove(id) ?? const <NodeEvent>[]) {
      _dispatch(e);
    }
    if (!(connecting && sid == null) &&
        !_tools.values.any((t) => t.connecting && t.sid == null)) {
      _early.clear();
    }
  }

  NodeTransport? _node;
  NodeTransport? _challengeNode;
  Obj? loginChallenge;
  int? verificationRetryAfter;
  bool _restoreEnabled = false, _restoring = false, _signingOut = false;
  Timer? _restoreTimer;
  int _restoreDelay = 2;
  bool get awaitingRestore => _restoreTimer != null;
  AccountRecovery _recovery = AccountRecovery.idle;
  String? _cachedAccountEmail;
  AccountRecovery get accountRecovery => _recovery;
  bool get recoveringAccount =>
      _recovery == AccountRecovery.checking ||
      _recovery == AccountRecovery.offline;
  String get accountStatus => switch (_recovery) {
    AccountRecovery.checking => '正在恢复登录…',
    AccountRecovery.offline when _cachedAccountEmail != null => '账号离线 · 正在重连',
    AccountRecovery.offline => '服务暂时不可用 · 正在重连',
    AccountRecovery.expired => '登录已过期',
    AccountRecovery.idle => signedIn ? '已登录' : '登录账号',
  };

  void prepareAccountRestore() {
    if (config.bidirectional &&
        !authenticated &&
        _recovery == AccountRecovery.idle) {
      _recovery = AccountRecovery.checking;
    }
  }

  void _retryRestore() {
    if (_disposed || !_restoreEnabled || _signingOut || signedIn) return;
    _restoreTimer?.cancel();
    _restoreTimer = Timer(Duration(seconds: _restoreDelay), () {
      if (_hasVisit || busy || guestStarting || loginChallenge != null) {
        _retryRestore();
      } else {
        unawaited(restoreOrStartGuest());
      }
    });
    _restoreDelay = (_restoreDelay * 2).clamp(2, 60);
  }

  void _stopRestoreRetry() {
    _restoreTimer?.cancel();
    _restoreTimer = null;
    _restoreDelay = 2;
  }

  Future<void> cancelLoginChallenge() async {
    final node = _challengeNode;
    loginChallenge = null;
    _challengeNode = null;
    if (node != null) {
      ++_identityAttempt;
      busy = false;
      await node.close();
    }
  }

  Future<Obj> resendLoginCode() {
    final node = _challengeNode;
    if (node == null) throw const RpcFailure('EXPIRED', '请重新登录');
    return node.call('login.email_code', {
      'challenge_id': loginChallenge!['challenge_id'],
    });
  }

  Future<void> verifyLogin(String code, {required bool remember}) async {
    final node = _challengeNode;
    if (node == null || busy) return;
    verificationRetryAfter = null;
    await _establish(
      guest: false,
      reuse: node,
      verification: {
        'challenge_id': loginChallenge!['challenge_id'],
        'email_code': code,
        'remember_device': remember,
        'device_name': config.name.trim(),
      },
    );
  }

  Future<void> restoreOrStartGuest() async {
    if (_disposed ||
        (authenticated && (!isGuest || !awaitingRestore)) ||
        _hasVisit ||
        busy ||
        guestStarting ||
        loginChallenge != null ||
        !config.bidirectional) {
      return;
    }
    final attempt = _identityAttempt + 1;
    _restoreEnabled = true;
    _restoreTimer?.cancel();
    _restoreTimer = null;
    if (_recovery != AccountRecovery.offline) {
      _recovery = AccountRecovery.checking;
    }
    await _establish(guest: false, restore: true);
    if (!_disposed &&
        attempt == _identityAttempt &&
        !authenticated &&
        !recoveringAccount) {
      await startGuest();
    }
  }

  NativeMedia? get nativeMedia => isSessionHost
      ? null
      : switch (_node) {
          NodeRpcClient n => n.media,
          _ => null,
        };
  StreamSubscription<NodeEvent>? _sub;
  final notices = StreamController<DeskNotice>.broadcast();
  final sound = StreamController<Uint8List>.broadcast();
  final toolEvents = StreamController<NodeEvent>.broadcast(sync: true);
  Obj seamlessStatus = {}, terminalStatus = {};
  String? openToolOnConnect;
  final preview = ValueNotifier<Preview?>(null);
  Obj? identity, invite;
  Obj capture = {};
  Obj? inputTarget;
  Timer? _inputLease;
  bool viewerMuted = false;
  Obj desktopSettings = {};
  Future<void> refreshDesktopSettings() async {
    final stamp = _epoch;
    final response = await call('config.get');
    if (stamp != _epoch || !authenticated) return;
    final settings = response['preferences']?['desktop_settings'];
    desktopSettings = settings is Map
        ? Map<String, dynamic>.from(settings)
        : {};
    changed();
  }

  Future<void> saveDesktopSetting(String key, dynamic value) async {
    final stamp = _epoch;
    final current = await call('config.get');
    if (stamp != _epoch || !authenticated) return;
    final prefs = Map<String, dynamic>.from(current['preferences']);
    final settings = Map<String, dynamic>.from(
      prefs['desktop_settings'] as Map? ?? {},
    );
    if (value == null) {
      settings.remove(key);
    } else {
      settings[key] = value;
    }
    prefs['desktop_settings'] = settings;
    final response = await call('config.put', {
      'expected_revision': current['revision'],
      'preferences': prefs,
    });
    if (stamp != _epoch || !authenticated) return;
    desktopSettings = Map<String, dynamic>.from(
      response['preferences']['desktop_settings'],
    );
    changed();
  }

  bool openFilesOnConnect = false, remoteProfiles = false;
  List<Obj>? profileFormats;
  bool extendedProfiles = false;
  bool remoteVirtualDisplay = false, virtualDisplayAuthorized = false;
  Obj? appliedRemoteProfile, nativeDisplaySize;
  Obj? negotiatedVideoFormat;
  VideoCodec? get confirmedVideoCodec {
    if (androidProjectionFrames) return null;
    final profile = isSessionHost ? capture['profile'] : appliedRemoteProfile;
    return (profile is Map ? VideoCodec.fromWire(profile['codec']) : null) ??
        VideoCodec.fromWire(negotiatedVideoFormat?['codec']);
  }

  int maxProfileBitrate = 120000000;
  String? virtualDisplayPlatform, appliedBitrateMode;
  List<Obj> mirrorProfiles = [];
  bool manualBitrate = false;
  String? profileSwitchError;
  Timer? _profileReply;
  bool get awaitingProfile => _profileReply != null;

  Future<void> requestProfile(Obj request) async {
    if (awaitingProfile) return;
    final session = sid;
    profileSwitchError = null;
    _profileReply = Timer(const Duration(seconds: 45), () {
      _profileReply = null;
      profileSwitchError = '主机还未确认切换。请查看实际画面分辨率，再试一次。';
      changed();
    });
    changed();
    try {
      await active('media.profile.request', request);
    } catch (_) {
      if (sid == session) {
        _profileReply?.cancel();
        _profileReply = null;
        changed();
      }
      rethrow;
    }
  }

  void _displayCapabilities(Obj p) {
    virtualDisplayPlatform = p['virtual_display_platform'] as String?;
    mirrorProfiles = (p['mirror_profiles'] as List? ?? const [])
        .whereType<Obj>()
        .toList();
    manualBitrate = (p['bitrate_modes'] as List? ?? const []).contains(
      'manual',
    );
    maxProfileBitrate = p['max_bitrate'] as int? ?? 120000000;
    nativeDisplaySize = p['native_display_size'] is Obj
        ? p['native_display_size'] as Obj
        : null;
    remoteProfiles = p['remote_profiles'] == true;
    profileFormats = p['profile_formats'] is List
        ? (p['profile_formats'] as List).whereType<Obj>().toList()
        : null;
    extendedProfiles =
        p['extended_profiles'] as bool? ?? (profileFormats != null);
    remoteVirtualDisplay = p['remote_virtual_display'] == true;
    virtualDisplayAuthorized = p['virtual_display_authorized'] == true;
  }

  final Map<String, Obj> transferHistory = {};
  bool inputLocked = false, changingInputLock = false;
  bool get canLockInput =>
      isSessionHost &&
      ready &&
      scopes.contains('input') &&
      defaultTargetPlatform == TargetPlatform.windows &&
      config.inputBackend == 'os';
  Future<void> setInputLock(bool enabled) async {
    if (!canLockInput || changingInputLock) return;
    final session = sid;
    changingInputLock = true;
    changed();
    try {
      final r = await active('host_input_lock.set', {'enabled': enabled});
      if (sid != session) return;
      _inputLease?.cancel();
      inputLocked = r['enabled'] == true;
      if (inputLocked) {
        final seconds = r['lease_seconds'] as int;
        _inputLease = Timer(Duration(seconds: seconds), () {
          if (sid == session) {
            inputLocked = false;
            changed();
          }
        });
      }
    } finally {
      if (sid == session) {
        changingInputLock = false;
        changed();
      }
    }
  }

  Future<void> setCapture(String method, Obj p) async {
    final session = sid;
    if (!ready || !isSessionHost || config.source != 'screen') {
      throw const RpcFailure('UNAVAILABLE', '需使用本机屏幕源启动被控会话');
    }
    final r = await active(method, p);
    if (session == sid && r.containsKey('profile')) {
      capture = {...r};
      changed();
    }
  }

  String? peerDisplayName;
  DateTime? inboundStarted;
  final approvedScopes = <String>{};
  final _hostCapabilities = <String, dynamic>{};
  bool permissionControlsReady = false, changingPermissions = false;
  int _permissionRevision = 0;
  String? inputDegradedReason;
  bool _inputNoticeDismissed = false;
  bool get showInputDegradedNotice =>
      ready &&
      !isSessionHost &&
      inputDegradedReason != null &&
      !_inputNoticeDismissed;

  void dismissInputDegradedNotice() {
    _inputNoticeDismissed = true;
    changed();
  }

  String get visitorName {
    final display =
        peerDisplayName ??
        devices
            .where((v) => v['device_id'] == peer)
            .firstOrNull?['display_name'];
    return display is String && display.trim().isNotEmpty ? display : '远端设备';
  }

  bool get hasInbound =>
      sessionCapability == null &&
      isSessionHost &&
      sid != null &&
      (ready || connecting);
  bool get canLockHostInputs =>
      canLockInput && _hostCapabilities['input'] == true;
  bool get canMuteHost =>
      hasInbound &&
      ready &&
      config.source == 'screen' &&
      _hostCapabilities['mute'] == true;
  bool get canHideHost {
    if (!hasInbound ||
        !ready ||
        config.source != 'screen' ||
        _hostCapabilities['privacy'] != true) {
      return false;
    }
    if (_hostCapabilities['windows'] != true) return true;
    return capture['display_id'] != null &&
        (_hostCapabilities['privacy_displays'] as List? ?? []).contains(
          capture['display_id'],
        );
  }

  bool _hasGroup(Set<String> set, String group) => group == 'input'
      ? set.contains('input')
      : set.any((s) => s.startsWith('$group.'));
  bool mayChangeGrant(String group) =>
      hasInbound &&
      ready &&
      permissionControlsReady &&
      !changingPermissions &&
      _hasGroup(approvedScopes, group);
  bool grantEnabled(String group) => _hasGroup(scopes, group);

  void _effective(Obj result) {
    final approved = result['approved_scopes'],
        effective = result['effective_scopes'];
    if (result['sid'] != sid ||
        result['generation'] != 1 ||
        approved is! List ||
        effective is! List ||
        !approved.every(approvedScopes.contains) ||
        !effective.every(approved.contains)) {
      throw const RpcFailure('INVALID_MESSAGE', '本场会话的权限回执无效');
    }
    scopes = Set<String>.from(effective);
    if (!scopes.contains('input')) {
      inputLocked = false;
      _inputLease?.cancel();
    }
    permissionControlsReady = true;
    _permissionRevision++;
    if (!canSend('clipboard') && !canReceive('clipboard')) {
      clipboardSync = false;
    }
  }

  String? _seamlessRead;
  bool _seamlessAgain = false;
  Future<void> _refreshSeamless(String session) async {
    if (_seamlessRead == session) {
      _seamlessAgain = true;
      return;
    }
    _seamlessRead = session;
    try {
      final status = await active('seamless.status');
      if (sid == session && ready && scopes.contains('seamless')) {
        seamlessStatus = status;
        changed();
      }
    } catch (_) {
      /* An unnegotiated or closed channel cannot supply live status. */
    } finally {
      if (_seamlessRead == session) {
        _seamlessRead = null;
        if (_seamlessAgain && sid == session && ready) {
          _seamlessAgain = false;
          unawaited(_refreshSeamless(session));
        }
      }
    }
  }

  Future<void> _readHostState(String id, {bool readGrants = true}) async {
    final revision = _permissionRevision;
    Future<void> grants() async {
      try {
        final r = await active('session.permissions.get');
        if (sid != id || !hasInbound || revision != _permissionRevision) return;
        _effective(r);
        changed();
      } on Object {
        // Older helpers keep the initial grants; their live toggles stay disabled.
      }
    }

    Future<void> platform() async {
      if (config.source != 'screen') return;
      try {
        final r = await call('platform.permissions');
        if (sid != id || !hasInbound) return;
        _hostCapabilities.addAll(r);
        changed();
      } on Object {
        /* Native controls require a successful capability probe. */
      }
    }

    Future<void> terminal() async {
      try {
        final r = await active('terminal.overview');
        if (sid == id && ready && hasInbound) {
          terminalStatus = r;
          changed();
        }
      } catch (_) {}
    }

    await Future.wait([
      if (readGrants) grants(),
      platform(),
      if (scopes.contains('terminal') &&
          sessionExtensions.contains('rd.term.v1'))
        terminal(),
      if (scopes.contains('seamless') &&
          sessionExtensions.contains('rd.seamless.v1'))
        _refreshSeamless(id),
    ]);
  }

  Future<void> setSessionGrant(String group, bool enabled) async {
    if (!const {'input', 'clipboard', 'file'}.contains(group) ||
        !mayChangeGrant(group)) {
      throw const RpcFailure('FORBIDDEN', '此操作超出本次批准的权限');
    }
    if (grantEnabled(group) == enabled) return;
    final id = sid;
    changingPermissions = true;
    changed();
    try {
      final r = await active('session.permissions.set', {group: enabled});
      if (id != sid || !hasInbound) return;
      _effective(r);
      if (group == 'clipboard' && enabled && config.source == 'screen') {
        clipboardSync = true;
      }
    } finally {
      if (id == sid) {
        changingPermissions = false;
        changed();
      }
    }
  }

  List<Obj> devices = [];
  DeviceNames? _names;
  Map<String, String> _aliases = {};
  List<Obj> get directoryForDisplay => [
    for (final device in devices)
      if (device['device_id'] is String && device['revoked'] != true)
        {
          ...device,
          if (_aliases[device['device_id']] case final String name)
            'display_name': name,
        },
  ];
  Future<void> renameDevice(String id, String value) async {
    final name = value.trim();
    if (!signedIn ||
        name.isEmpty ||
        name.length > 64 ||
        !devices.any((x) => x['device_id'] == id && x['revoked'] != true)) {
      throw const RpcFailure('INVALID_MESSAGE', '请输入有效的设备名称');
    }
    final stamp = _epoch, names = _names ??= DeviceNames(config);
    await names.set(id, name);
    if (stamp == _epoch && signedIn) {
      _aliases[id] = name;
      changed();
    }
  }

  void _refreshDeviceNames() {
    _aliases =
        _names?.read(devices.map((x) => x['device_id']).whereType<String>()) ??
        {};
  }

  static Obj _readPath(dynamic value) => switch (value) {
    final Map map => Map<String, dynamic>.from(map),
    final String badge => {'badge': badge},
    _ => {},
  };
  bool? nativeVideoActive;
  bool androidProjectionFrames = false;
  Obj stats = {}, path = {}, proof = {}, wakeJobs = {}, inputEcho = {};
  Obj lastSessionPath = {};
  final transfers = <String, Obj>{};
  final clips = <Obj>[];
  String? sid, peer;
  Set<String> sessionExtensions = {};
  Set<String> _pendingPortRequests = {};
  Obj micStatus = {}, gamepadStatus = {};
  Set<String> scopes = {};
  bool connecting = false,
      ready = false,
      busy = false,
      mask = false,
      mute = false,
      clipboardSync = false;
  String? error;
  List<String> get diagnostics => _node?.diagnostics ?? const [];
  bool get authenticated => identity != null;
  bool get signedIn => authenticated && identity!['guest'] != true;
  bool get isGuest => identity?['guest'] == true;
  bool guestStarting = false;
  bool _guestReconnecting = false;
  bool get guestReconnecting => authenticated && isGuest && _guestReconnecting;
  bool get signalingOnline => authenticated && !guestReconnecting;
  String? guestError;
  int _identityAttempt = 0;
  bool get _hasVisit =>
      invite != null ||
      sid != null ||
      connecting ||
      _tools.values.any((t) => t._hasVisit);
  String? sessionRole, sessionCapability;
  int sessionAttempt = 0;
  bool get toolWindowAlive => !_disposed && authenticated;
  (int, String, String, String)? _toolEnd;

  /// A prior window must not show a later device or tool's exit reason.
  String? toolEndMessage(int attempt, String device, String capability) {
    final ended = _toolEnd;
    return ended != null &&
            ended.$1 == attempt &&
            ended.$2 == device &&
            ended.$3 == capability
        ? ended.$4
        : null;
  }

  String? viewingPlatform;
  bool get viewingMobile => isMobileShareHost(viewingPlatform);
  Timer? _projectionDeadline;
  static const projectionConnectTimeout = Duration(seconds: 75);
  Set<String> accountCapabilities = {};
  bool? gamepadAuto;
  bool supportsAccountCapabilities = false;
  bool get isSessionHost =>
      sessionRole == 'host' ||
      (sessionRole == null && !config.bidirectional && config.host);
  bool get host => isSessionHost;
  bool _incoming = false;
  String sameAccountApproval = 'ask';
  Set<String> autoScopes = {'view'};
  bool? _incomingIntent;
  bool get allowIncoming => authenticated && _incoming;
  bool get changingIncoming => _incomingIntent != null;
  bool _disposed = false;
  int _epoch = 0, _refresh = 0;
  final _closedSids = <String>{};
  final _knownPeer = <String, String>{};
  String? _pendingPeerKey;
  String? paired(String device) => _knownPeer[device];
  Future<void> forgetPairing(String device) async {
    final key = paired(device);
    if (key == null) return;
    if ((peer == device && (ready || connecting)) ||
        invite?['peer_id'] == device ||
        _tools.values.any((t) => t.boundPeer == device && t._hasVisit)) {
      throw const RpcFailure('CONFLICT', '请先结束与此设备的会话或访问请求');
    }
    final stamp = _epoch;
    if (config.bidirectional) {
      final result = await call('pairings.forget', {
        'device_id': device,
        'expected_key': key,
      });
      if (result['forgotten'] != true) {
        throw const RpcFailure('CONFLICT', '配对记录已变化，请重新登录后再试');
      }
    }
    if (stamp == _epoch && _knownPeer[device] == key) {
      _knownPeer.remove(device);
      changed();
    }
  }

  void alert(String msg, {NoticeKind kind = NoticeKind.info}) {
    if (!_disposed) notices.add(DeskNotice(msg, kind: kind, sessionId: sid));
  }

  void changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> Function(String)? _handoffPrompt;

  void _resetSession() {
    _handoffPrompt = null;
    _projectionDeadline?.cancel();
    _projectionDeadline = null;
    viewingPlatform = null;
    inputDegradedReason = null;
    _inputNoticeDismissed = false;
    openToolOnConnect = null;
    openFilesOnConnect = false;
    sessionRole = null;
    sessionCapability = null;
    peerDisplayName = null;
    inboundStarted = null;
    approvedScopes.clear();
    _hostCapabilities.clear();
    permissionControlsReady = false;
    changingPermissions = false;
    _permissionRevision++;
    _pendingPeerKey = null;
    sid = null;
    peer = null;
    ready = false;
    connecting = false;
    scopes = {};
    sessionExtensions = {};
    _pendingPortRequests.clear();
    micStatus = {};
    gamepadStatus = {};
    seamlessStatus = {};
    terminalStatus = {};
    preview.value = null;
    nativeVideoActive = null;
    androidProjectionFrames = false;
    stats = {};
    if (path['badge'] case final String badge
        when const {'LAN', 'IPv6', 'P2P', 'RELAY'}.contains(badge)) {
      lastSessionPath = {
        'badge': badge,
        if (path['rtt_ms'] is num) 'rtt_ms': path['rtt_ms'],
      };
    }
    path = {};
    proof = {};
    _displayCapabilities({});
    appliedRemoteProfile = null;
    negotiatedVideoFormat = null;
    appliedBitrateMode = null;
    profileSwitchError = null;
    _profileReply?.cancel();
    _profileReply = null;
    for (final entry in transfers.entries) {
      transferHistory[entry.key] = {
        ...entry.value,
        if (!{'已完成', '已拒绝', '失败'}.contains(entry.value['state']))
          'state': '会话已结束',
      };
    }
    while (transferHistory.length > 100) {
      transferHistory.remove(transferHistory.keys.first);
    }
    transfers.clear();
    clips.clear();
    mask = false;
    mute = false;
    clipboardSync = false;
    inputEcho = {};
    capture = {};
    inputTarget = null;
    _inputLease?.cancel();
    inputLocked = false;
    changingInputLock = false;
  }

  Future<Obj> _registrationCall(String method, [Obj params = const {}]) async {
    final target = NodeConfig(
      renderMedia: false,
      server: config.server,
      ca: config.ca,
      executable: config.executable,
      environment: config.environment,
    );
    final disposable = await start(target);
    try {
      return await disposable.call(method, {
        'server': target.server.trim(),
        ...params,
      });
    } finally {
      await disposable.close();
    }
  }

  Future<({bool requiresCode, bool open})> registrationPolicy() async {
    final policy = await _registrationCall('account.registration_policy');
    return (
      requiresCode: policy['registration_email_verification'] == true,
      open: policy['registration_mode'] == 'open',
    );
  }

  final _mailCooldowns = <(String, String, String), Timer>{};
  final _mailRequests = <(String, String, String)>{};
  final registrationMailChanges = ValueNotifier<int>(0);

  (String, String, String) _mailKey(String email) =>
      (config.server.trim(), config.ca.trim(), email.trim().toLowerCase());

  int registrationMailCooldown(String email) {
    final timer = _mailCooldowns[_mailKey(email)];
    return timer == null ? 0 : (60 - timer.tick).clamp(0, 60);
  }

  bool requestingRegistrationMail(String email) =>
      _mailRequests.contains(_mailKey(email));

  Future<void> requestRegistrationEmailCode(
    String email,
    String inviteCode,
  ) async {
    final key = _mailKey(email);
    if (_mailCooldowns.containsKey(key) || !_mailRequests.add(key)) {
      throw const RpcFailure('RATE_LIMITED', '请稍后再获取验证码');
    }
    registrationMailChanges.value++;
    try {
      await _registrationCall('account.email_code', {
        'email': email.trim(),
        if (inviteCode.trim().isNotEmpty) 'invite_code': inviteCode.trim(),
      });
      if (!_disposed) {
        _mailCooldowns[key] = Timer.periodic(const Duration(seconds: 1), (
          timer,
        ) {
          if (timer.tick >= 60) {
            timer.cancel();
            _mailCooldowns.remove(key);
          }
          registrationMailChanges.value++;
        });
      }
    } finally {
      _mailRequests.remove(key);
      if (!_disposed) registrationMailChanges.value++;
    }
  }

  Future<void> registerAccount(
    String email,
    String password,
    String inviteCode, {
    String? emailCode,
  }) async {
    await _registrationCall('account.register', {
      'email': email.trim(),
      'password': password,
      if (inviteCode.trim().isNotEmpty) 'invite_code': inviteCode.trim(),
      'email_code': ?emailCode,
    });
  }

  Future<void> startGuest({bool force = false}) async {
    if (_disposed ||
        !config.bidirectional ||
        signedIn ||
        busy ||
        recoveringAccount ||
        (!force && (guestStarting || authenticated))) {
      return;
    }
    if (_hasVisit) throw const RpcFailure('CONFLICT', '请先结束当前访问');
    if (force && authenticated) {
      final reset = _identityAttempt + 1;
      await disconnectIdentity();
      if (_disposed || _identityAttempt != reset || busy || signedIn) return;
    }
    await _establish(guest: true);
  }

  Future<void> login() async {
    if (_disposed ||
        (busy && !_restoring) ||
        recoveringAccount ||
        signedIn ||
        loginChallenge != null) {
      return;
    }
    if (_hasVisit) {
      error = '请先结束当前访问，再登录账号。';
      changed();
      return;
    }
    // A failed account login must leave an existing guest reachable.
    final resumeStartup = guestStarting && !authenticated;
    final attempt = _identityAttempt + 1;
    await _establish(guest: false);
    if (resumeStartup &&
        attempt == _identityAttempt &&
        !_disposed &&
        !authenticated &&
        loginChallenge == null &&
        !busy) {
      unawaited(startGuest());
    }
  }

  Future<void> _establish({
    required bool guest,
    bool restore = false,
    NodeTransport? reuse,
    Obj? verification,
  }) async {
    final attempt = ++_identityAttempt;
    final params =
        verification ??
        <String, dynamic>{
          'server': config.server.trim(),
          if (!restore) 'name': config.name.trim(),
          if (restore && config.ca.trim().isNotEmpty) 'ca': config.ca.trim(),
          if (!guest && !restore) 'email': config.email.trim(),
          if (!guest && !restore) 'password': config.password,
        };
    _restoring = restore;
    guestStarting = guest;
    busy = !guest;
    if (guest) {
      guestError = null;
    } else {
      error = null;
    }
    changed();
    NodeTransport? candidate;
    StreamSubscription<NodeEvent>? events;
    var installed = false, restoredCandidate = false;
    final pending = <NodeEvent>[];
    bool current() => !_disposed && attempt == _identityAttempt;
    try {
      final node =
          reuse ??
          await start(
            guest
                ? NodeConfig(
                    bidirectional: true,
                    renderMedia: false,
                    server: config.server,
                    name: config.name,
                    executable: config.executable,
                    ca: config.ca,
                    source: config.source,
                    inputBackend: config.inputBackend,
                    environment: config.environment,
                  )
                : config,
          );
      candidate = node;
      if (!current()) return;
      events = node.events.listen((event) {
        if (_disposed) return;
        if (current() &&
            restore &&
            !installed &&
            event.method == 'auth.restoring') {
          _cachedAccountEmail = event.data['email'] as String?;
          return;
        }
        if (installed) {
          if (identical(_node, node)) _dispatch(event);
        } else if (current() &&
            event.method != 'presence' &&
            pending.length < 32) {
          pending.add(event);
        }
      });
      final method = guest
          ? 'guest.start'
          : restore
          ? 'auth.restore'
          : verification != null
          ? 'login.verify'
          : 'login';
      final me = await node.call(method, params);
      if (!current()) return;
      if (restore && me['restored'] is! bool) {
        throw const RpcFailure('PROTOCOL', '登录恢复响应格式错误');
      }
      if (restore && me['restored'] == false) {
        _recovery = _cachedAccountEmail == null
            ? AccountRecovery.idle
            : AccountRecovery.expired;
        _cachedAccountEmail = null;
        _stopRestoreRetry();
        return;
      }
      restoredCandidate = restore;
      if (method == 'login' && me['mfa_required'] == true) {
        if (me['challenge_id'] is! String ||
            (me['challenge_id'] as String).isEmpty ||
            me['masked_email'] is! String) {
          throw const RpcFailure('PROTOCOL', '验证请求无效');
        }
        _challengeNode = node;
        loginChallenge = me;
        return;
      }
      if (reuse != null) {
        _challengeNode = null;
        loginChallenge = null;
      }
      if (config.bidirectional &&
          (me['mode'] != (guest ? 'guest' : 'bidirectional') ||
              me['incoming_enabled'] is! bool ||
              (guest && me['guest'] != true))) {
        throw const RpcFailure('UNAVAILABLE', '请更新桌面节点以使用此连接模式');
      }
      final keys = <String, String>{};
      if (!guest && config.bidirectional) {
        final snapshot = await node.call('pairings.list');
        if (!current()) return;
        final items = snapshot['pairings'];
        if (items is! List) throw const RpcFailure('UNAVAILABLE', '无法读取本机配对记录');
        for (final item in items) {
          if (item
              case {
                'device_id': final String id,
                'public_key': final String key,
              }
              when id.isNotEmpty &&
                  RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(key) &&
                  !keys.containsKey(id)) {
            keys[id] = key;
          } else {
            throw const RpcFailure('UNAVAILABLE', '本机配对记录格式错误');
          }
        }
      }
      final directory = guest
          ? <Obj>[]
          : ((await node.call('devices.list'))['devices'] as List)
                .whereType<Obj>()
                .toList();
      if (!current()) return;
      if (_hasVisit) throw const RpcFailure('CONFLICT', '请先结束当前访问');
      if (pending.any(
        (e) => e.method == 'node.exit' || e.method == 'signal.closed',
      )) {
        throw const RpcFailure('CLOSED', '节点在建立连接时离线');
      }
      final oldNode = _node;
      final oldEvents = _sub;
      final wasGuest = authenticated && isGuest;
      ++_epoch;
      _node = node;
      _sub = events;
      installed = true;
      _knownPeer
        ..clear()
        ..addAll(keys);
      _closedSids.clear();
      _incomingIntent = null;
      _incoming = config.bidirectional
          ? me['incoming_enabled'] == true
          : config.host;
      sameAccountApproval = 'ask';
      autoScopes = {'view'};
      accountCapabilities = {};
      gamepadAuto = null;
      supportsAccountCapabilities = false;
      _readIncomingPolicy(me);
      if (!guest) {
        _recovery = AccountRecovery.idle;
        _cachedAccountEmail = null;
        _restoreEnabled = config.bidirectional;
        _stopRestoreRetry();
      }
      identity = me;
      if (restore && me['email'] is String) config.email = me['email'];
      _guestReconnecting = false;
      devices = directory;
      _names = guest ? null : DeviceNames(config);
      _refreshDeviceNames();
      guestError = null;
      for (final event in pending) {
        _dispatch(event);
      }
      changed();
      if (!guest && signedIn) {
        unawaited(refreshDesktopSettings().catchError((Object _) {}));
      }
      await oldEvents?.cancel();
      if (oldNode != null && !identical(oldNode, node)) {
        await _closeIdentity(oldNode, wasGuest);
      }
    } catch (e) {
      if (current()) {
        if (guest) {
          guestError = e.toString();
        } else if (!restore) {
          error = e.toString();
          if (e is RpcFailure) verificationRetryAfter = e.retryAfter;
        } else if (!restoredCandidate &&
            e is RpcFailure &&
            (e.code == 'METHOD_NOT_FOUND' ||
                e.message.contains('unknown method'))) {
          _recovery = AccountRecovery.idle;
          _cachedAccountEmail = null;
          _stopRestoreRetry();
        } else if (e is RpcFailure &&
            e.code == 'UNAUTHENTICATED' &&
            !restoredCandidate) {
          _recovery = AccountRecovery.expired;
          _cachedAccountEmail = null;
          _stopRestoreRetry();
        } else {
          _recovery = AccountRecovery.offline;
          _retryRestore();
        }
      }
    } finally {
      if (!installed) {
        await events?.cancel();
        if (candidate != null && !identical(candidate, _challengeNode)) {
          await _closeIdentity(candidate, guest);
        }
      }
      if (current()) {
        busy = false;
        guestStarting = false;
        _restoring = false;
        changed();
      }
    }
  }

  Future<void> _closeIdentity(NodeTransport node, bool guest) async {
    if (guest) {
      try {
        await node.call('guest.stop').timeout(const Duration(seconds: 2));
      } catch (_) {
        // Closing stdin also releases this ephemeral guest on the node.
      }
    }
    await node.close();
  }

  void _readIncomingPolicy(Obj value) {
    if (value['gamepad_auto'] case final bool automatic) {
      gamepadAuto = automatic;
    }
    if (value['account_capabilities'] case final List caps) {
      supportsAccountCapabilities = true;
      accountCapabilities = caps
          .whereType<String>()
          .where(capabilityLabels.containsKey)
          .toSet();
    }
    if (value['same_account_approval'] case 'auto' || 'ask') {
      sameAccountApproval = value['same_account_approval'] as String;
    }
    if (value['auto_scopes'] case final List permissions) {
      autoScopes = permissions
          .whereType<String>()
          .where(allScopes.contains)
          .toSet();
    }
  }

  Future<void> setAllowIncoming(bool enabled) => _setIncoming(enabled: enabled);
  Future<void> setIncomingPolicy({
    String? approval,
    Set<String>? scopes,
    Set<String>? capabilities,
    bool? gamepad,
  }) => _setIncoming(
    gamepad: gamepad,
    approval: approval,
    permissions: scopes,
    capabilities: capabilities,
  );

  Future<void> _setIncoming({
    bool? enabled,
    String? approval,
    Set<String>? permissions,
    Set<String>? capabilities,
    bool? gamepad,
  }) async {
    if (!authenticated) throw const RpcFailure('CLOSED', '请先登录');
    if (changingIncoming) throw const RpcFailure('CONFLICT', '正在更新入站设置');
    if (approval != null && !{'ask', 'auto'}.contains(approval)) {
      throw const RpcFailure('INVALID_MESSAGE', '无法识别此响应方式');
    }
    if (permissions != null &&
        (!permissions.contains('view') ||
            !permissions.every(allScopes.contains))) {
      throw const RpcFailure('INVALID_MESSAGE', '请检查自动连接的权限');
    }
    if (capabilities != null &&
        (!supportsAccountCapabilities ||
            !capabilities.every(capabilityLabels.containsKey))) {
      throw const RpcFailure('UNAVAILABLE', '节点不支持此工具访问设置');
    }
    if (gamepad != null && gamepadAuto == null) {
      throw const RpcFailure('UNAVAILABLE', '节点不支持手柄自动映射');
    }
    if ((gamepad == null || gamepad == gamepadAuto) &&
        (capabilities == null ||
            setEquals(capabilities, accountCapabilities)) &&
        (enabled == null || enabled == allowIncoming) &&
        (approval == null || approval == sameAccountApproval) &&
        (permissions == null || setEquals(permissions, autoScopes))) {
      return;
    }
    if (!config.bidirectional) {
      throw const RpcFailure('UNAVAILABLE', '专用节点不支持更新入站设置');
    }
    final stamp = _epoch, hostSession = isSessionHost ? sid : null;
    _incomingIntent = enabled ?? allowIncoming;
    changed();
    try {
      final result = await call('incoming.set', {
        'enabled': ?enabled,
        'same_account_approval': ?approval,
        'gamepad_auto': ?gamepad,
        if (capabilities != null) 'account_capabilities': capabilities.toList(),
        if (permissions != null)
          'auto_scopes': allScopes.where(permissions.contains).toList(),
      });
      if (stamp != _epoch) return;
      if (result['enabled'] is! bool ||
          (gamepad != null && result['gamepad_auto'] != gamepad) ||
          (capabilities != null &&
              (result['account_capabilities'] is! List ||
                  !setEquals(
                    capabilities,
                    (result['account_capabilities'] as List)
                        .whereType<String>()
                        .toSet(),
                  ))) ||
          (enabled != null && result['enabled'] != enabled) ||
          (approval != null && result['same_account_approval'] != approval) ||
          (permissions != null &&
              (result['auto_scopes'] is! List ||
                  !setEquals(
                    permissions,
                    (result['auto_scopes'] as List).whereType<String>().toSet(),
                  )))) {
        throw const RpcFailure('UNAVAILABLE', '节点未确认入站设置');
      }
      _incoming = result['enabled'] as bool;
      _readIncomingPolicy(result);
      if (!_incoming) {
        invite = null;
        if (hostSession != null && sid == hostSession) {
          _rememberClosed(hostSession);
          _resetSession();
        }
      }
    } finally {
      if (stamp == _epoch) {
        _incomingIntent = null;
        changed();
      }
    }
  }

  Future<void> refresh() async {
    if (!signedIn) return;
    final epoch = _epoch, n = ++_refresh;
    final res = await call('devices.list');
    if (epoch != _epoch || n != _refresh) return;
    devices = (res['devices'] as List).whereType<Obj>().toList();
    _refreshDeviceNames();
    changed();
  }

  final _sessionTrace = SessionDiagnostics.local;
  int _nextTraceSample = 0;
  int _nextSeamlessSample = 0;

  void _recordSession(SessionTrace event, {Object? reason, Object? rtt, int? elapsed}) {
    _sessionTrace.add(
      event, attempt: sessionAttempt, host: isSessionHost,
      fusion: sessionCapability == 'seamless', input: scopes.contains('input'),
      wasReady: ready, elapsed: elapsed, reason: reason, rtt: rtt,
    );
  }

  Future<Obj> call(String m, [Obj p = const {}]) {
    final node = _node;
    if (m == 'assist.create' && guestReconnecting) {
      return Future.error(const RpcFailure('OFFLINE', '协助服务正在重连'));
    }
    if (node == null) return Future.error(const RpcFailure('CLOSED', '请先登录节点'));
    if (m != 'seamless.status' && m != 'seamless.window.attach' &&
        m != 'seamless.local.list') {
      return node.call(m, p);
    }
    return _traceSeamlessRpc(node, m, p);
  }

  Future<Obj> _traceSeamlessRpc(NodeTransport node, String method, Obj p) async {
    final start = _sessionTrace.elapsedMs();
    final attempt = sessionAttempt, host = isSessionHost;
    final input = scopes.contains('input');
    Object? failure;
    try {
      return await node.call(method, p);
    } catch (e) {
      failure = e is RpcFailure ? e.code : 'other';
      rethrow;
    } finally {
      final now = _sessionTrace.elapsedMs();
      if (failure != null || method == 'seamless.window.attach' ||
          now >= _nextSeamlessSample) {
        _nextSeamlessSample = now + 2000;
        _sessionTrace.add(
          SessionTrace.seamlessRpc, attempt: attempt, host: host, fusion: true,
          input: input, elapsed: now - start, reason: failure,
        );
      }
    }
  }

  Future<Obj> active(String m, [Obj p = const {}]) {
    final session = sid;
    if (session == null) {
      return Future.error(const RpcFailure('CLOSED', '会话已结束'));
    }
    return call(m, {...p, 'sid': session, 'generation': 1});
  }

  Future<void> connect({
    required String device,
    String? key,
    required Set<String> grants,
    required String mode,
    required bool fallback,
    String? approval,
    String? grantId,
    String? capability,
    String? platform,
    Future<bool> Function()? confirmHandoff,
    Future<void> Function()? onHandoffStarted,
  }) => _connect(
    null,
    device: device,
    key: key,
    grants: grants,
    mode: mode,
    fallback: fallback,
    approval: approval,
    grantId: grantId,
    capability: capability,
    platform: platform,
    confirmHandoff: confirmHandoff,
    onHandoffStarted: onHandoffStarted,
  );

  Future<void> _connect(
    Obj? verifiedInvitation, {
    required String device,
    String? key,
    required Set<String> grants,
    required String mode,
    required bool fallback,
    String? approval,
    String? grantId,
    String? capability,
    String? platform,
    Future<bool> Function()? confirmHandoff,
    Future<void> Function()? onHandoffStarted,
    String? handoffNonce,
  }) async {
    final pending = verifiedInvitation ?? invite;
    if (!signedIn && approval == null) {
      throw const RpcFailure('UNAUTHENTICATED', '请先登录再发起远控');
    }
    if (connecting ||
        ready ||
        (invite != null && (approval == null || verifiedInvitation != null))) {
      throw const RpcFailure('CONFLICT', '请先完成当前连接或审批');
    }
    final targetPlatform =
        platform ??
        devices.where((e) => e['device_id'] == device).firstOrNull?['platform']
            as String?;
    final mobile = approval == null && isMobileShareHost(targetPlatform);
    if (mobile && (capability != null || !grants.contains('view'))) {
      throw const RpcFailure('UNSUPPORTED', '这台移动设备仅支持观看共享画面');
    }
    final requested = mobile ? {'view'} : grants;
    final knownKey = paired(device);
    if (knownKey != null && key != null && knownKey != key) {
      throw const RpcFailure('IDENTITY_MISMATCH', '这台设备的身份已变化，连接已停止。');
    }
    if (approval != null &&
        config.bidirectional &&
        (!allowIncoming ||
            _incomingIntent == false ||
            pending?['sid'] != approval)) {
      throw const RpcFailure('FORBIDDEN', '此访问请求已失效');
    }
    final epoch = _epoch;
    final expectedRole = approval == null ? 'viewer' : 'host';
    sessionRole = expectedRole;
    sessionCapability =
        capability ??
        (approval != null ? (pending?['capability'] as String?) : null);
    final attempt = ++sessionAttempt;
    final offerHandoff = approval == null && grantId == null &&
        capability == null && !mobile && requested.contains('input') &&
        (confirmHandoff != null || handoffNonce != null);
    if (offerHandoff && confirmHandoff != null && handoffNonce == null) {
      final openTool = openToolOnConnect;
      _handoffPrompt = (nonce) async {
        final elapsed = Stopwatch()..start();
        if (_epoch != epoch || sessionAttempt != attempt || !signedIn) return;
        try {
          if (!await confirmHandoff() ||
              _epoch != epoch ||
              sessionAttempt != attempt ||
              !signedIn ||
              connecting ||
              ready) {
            return;
          }
          if (elapsed.elapsed >= const Duration(seconds: 25)) {
            alert('接管确认已过期，请重新连接。', kind: NoticeKind.warning);
            return;
          }
          openToolOnConnect = openTool;
          await _connect(null, device: device, key: key, grants: requested,
            mode: mode, fallback: fallback, platform: platform, handoffNonce: nonce);
          await onHandoffStarted?.call();
        } catch (e) {
          if (e is! RpcFailure || e.code != 'CANCELLED') {
            alert(userActionError(e), kind: NoticeKind.error);
          }
        }
      };
    }
    viewingPlatform = approval == null ? targetPlatform : null;
    if (approval != null) {
      peerDisplayName = pending?['peer_name'] as String?;
      inboundStarted = DateTime.now();
    }
    _pendingPeerKey =
        key ??
        devices
                .where((e) => e['device_id'] == device)
                .firstOrNull?['public_key']
            as String?;
    connecting = true;
    peer = device;
    scopes = {...requested};
    approvedScopes.addAll(requested);
    proof = {};
    _displayCapabilities({});
    appliedRemoteProfile = null;
    negotiatedVideoFormat = null;
    appliedBitrateMode = null;
    profileSwitchError = null;
    _profileReply?.cancel();
    _profileReply = null;
    error = null;
    if (approval != null) sid = approval;
    if (mobile) {
      _projectionDeadline = Timer(projectionConnectTimeout, () {
        if (_epoch != epoch || sessionAttempt != attempt || !connecting) return;
        unawaited(disconnect().catchError((Object _) {}));
        alert('连接手机超时。请打开手机上的筝序，确认屏幕共享后重试。', kind: NoticeKind.warning);
      });
    }
    changed();
    final started = _sessionTrace.elapsedMs();
    _recordSession(SessionTrace.connecting);
    try {
      final res = await call(approval == null ? 'connect' : 'approve', {
        'peer_id': device,
        'pinned_key': ?key,
        'scopes': requested.toList(),
        'capability': ?sessionCapability,
        'preferred': mode,
        'allow_fallback': fallback,
        'sid': ?approval,
        'grant_id': ?grantId,
        if (offerHandoff) 'desktop_handoff': true,
        if (offerHandoff) 'handoff_nonce': ?handoffNonce,
        if (this case _ToolDesk(isViewerWorkspace: true)) 'preview_only': true,
      });
      if (epoch != _epoch) return;
      if (attempt != sessionAttempt || (!connecting && !ready)) {
        // Local cancel can precede the connect RPC response. Close only its sid.
        final stale = res['sid'];
        if (stale is String && !_closedSids.contains(stale) && sid != stale) {
          _rememberClosed(stale);
          await call('disconnect', {'sid': stale, 'generation': 1});
        }
        throw const RpcFailure('CANCELLED', '连接已取消');
      }
      if (_closedSids.contains(res['sid'])) return;
      if (config.bidirectional && res['role'] != expectedRole) {
        throw const RpcFailure('INVALID_MESSAGE', '会话方向与请求不符');
      }
      sid = res['sid'] as String;
      invite = null;
      _recordSession(SessionTrace.connectAccepted, elapsed: _sessionTrace.elapsedMs() - started);
      _claimPending(sid!);
    } catch (e) {
      if (epoch != _epoch ||
          attempt != sessionAttempt ||
          (!connecting && !ready)) {
        throw const RpcFailure('CANCELLED', '连接已取消');
      }
      _recordSession(
        SessionTrace.connectFailed, reason: e is RpcFailure ? e.code : 'other',
        elapsed: _sessionTrace.elapsedMs() - started,
      );
      _resetSession();
      if (e is RpcFailure && e.code == 'IDENTITY_MISMATCH') {
        throw const RpcFailure('IDENTITY_MISMATCH', '这台设备的身份已变化，连接已停止。');
      }
      rethrow;
    } finally {
      changed();
    }
  }

  // A legacy tool-only invitation uses view as a transport marker. Older
  // desktop nodes cannot guarantee that approving it won't start capture.
  static bool _legacyToolOnly(Set<String> requested) =>
      requested.length > 1 &&
      requested.every(
        const {
          'view',
          'terminal',
          'seamless',
          'file.read',
          'file.write',
          'clipboard.read',
          'clipboard.write',
        }.contains,
      );

  Future<void> _answerVerifiedAccountInvite(String id, Obj event) async {
    final remote = event['peer_id'], key = event['peer_key'];
    final raw = event['scopes'];
    final tool = event['capability'];
    final permitted = tool == null ? autoScopes : capabilityScopes[tool];
    final asked = raw is List && raw.every((scope) => scope is String)
        ? Set<String>.from(raw)
        : <String>{};
    final granted = permitted == null
        ? <String>{}
        : asked.intersection(permitted);
    if (tool != null && !autoScopes.contains('input')) granted.remove('input');
    final eligible =
        remote is String &&
        key is String &&
        key.isNotEmpty &&
        (tool == null
            ? granted.contains('view') && !_legacyToolOnly(asked)
            : accountCapabilities.contains(tool) &&
                  permitted != null &&
                  asked.every(permitted.contains) &&
                  granted.isNotEmpty &&
                  !(granted.length == 1 && granted.contains('input')));
    try {
      if (!eligible) {
        await _declineVerifiedAccountInvite(id, event);
        return;
      }
      await _connect(
        event,
        device: remote,
        key: key,
        grants: granted,
        mode: 'builtin.rtc',
        fallback: false,
        approval: id,
        capability: tool as String?,
      );
    } catch (_) {
      // The node re-checks the identity, pairing, expiry and signed scopes on
      // approve. A failed compatibility approval must never become a prompt.
      try {
        await _declineVerifiedAccountInvite(id, event);
      } catch (_) {}
      alert('同账号连接未能建立，请检查两端版本和本机访问设置。', kind: NoticeKind.error);
      changed();
    }
  }

  Future<void> _declineVerifiedAccountInvite(String id, Obj event) async {
    // _dispatch() has already routed the verified event by peer and tool. A
    // rejected request must not become the tool's current session or visible
    // invite merely to pass the public RPC's current-session check.
    final self = this;
    if (self is _ToolDesk &&
        event['peer_id'] == self.boundPeer &&
        event['capability'] == self.kind &&
        self.owner._tools[(self.boundPeer, self.kind)] == self) {
      await self.owner.call('decline', {'sid': id});
    } else {
      await decline(id);
    }
  }

  Future<void> decline(String id) async {
    try {
      await call('decline', {'sid': id});
    } finally {
      if (invite?['sid'] == id) invite = null;
      changed();
    }
  }

  /// End screen sharing with this device in either desktop mode. Other peers
  /// and independent file, terminal and port-forwarding jobs keep their leases.
  Future<void> stopSharingWith(String device) async {
    final sessions = [this, ...toolSessions, ...viewerWorkspaces]
        .where(
          (s) =>
              s.peer == device &&
              (s.sessionCapability == null ||
                  s.sessionCapability == 'seamless') &&
              (s.sid != null || s.connecting),
        )
        .toList();
    await Future.wait(sessions.map((s) => s.disconnect()));
  }

  Future<void> disconnect() async {
    final id = sid;
    if (connecting && (viewingMobile || id == null)) {
      if (id != null) _rememberClosed(id);
      _resetSession();
      changed();
      if (id != null) await call('disconnect', {'sid': id, 'generation': 1});
      return;
    }
    if (id == null) return;
    await active('disconnect');
    if (sid == id) {
      _rememberClosed(id);
      _resetSession();
    }
    changed();
  }

  Future<void> wake(String device) async {
    final epoch = _epoch;
    var job = await call('wake', {'device_id': device});
    for (var i = 0; epoch == _epoch && i < 32; i++) {
      wakeJobs[device] = job['state'];
      changed();
      if (!['sent', 'queued'].contains(job['state'])) break;
      await Future<void>.delayed(const Duration(seconds: 2));
      if (_epoch != epoch) return;
      job = await call('wake.status', {'wake_id': job['wake_id']});
    }
  }

  Future<void> revoke(String device) async {
    await call('devices.revoke', {'device_id': device});
    if (authenticated) await refresh();
  }

  Future<void> clipboard(String text) async {
    if (!ready || !canSend('clipboard')) {
      throw const RpcFailure('FORBIDDEN', '未获发送剪贴板权限');
    }
    final current = sid;
    final res = await active('clipboard.set', {'text': text});
    if (current != sid) return;
    if (res['suppressed'] == true) {
      alert('相同内容已抑制回传');
    } else {
      _clip(text, false);
    }
  }

  void _clip(String text, bool inbound) {
    clips.insert(0, {'text': text, 'inbound': inbound});
    if (clips.length > 25) clips.removeLast();
    changed();
  }

  bool canSend(String type) =>
      scopes.contains('$type.${isSessionHost ? 'read' : 'write'}');
  bool canReceive(String type) =>
      scopes.contains('$type.${isSessionHost ? 'write' : 'read'}');

  Future<void> sendFile(String source) async {
    if (!ready || !canSend('file')) {
      throw const RpcFailure('FORBIDDEN', '本次会话未开放文件发送');
    }
    final current = sid;
    final res = await active('file.send', {'path': source});
    if (sid != current) return;
    final id = res['file_id'] as String;
    transfers[id] = {
      ...res,
      'inbound': false,
      'state': '等待接收',
      'offset': 0,
      ...?transfers[id],
    };
    changed();
  }

  Future<void> fileAction(String id, String op) async {
    final current = sid;
    final result = await active('file.$op', {'file_id': id});
    if (current != sid) return;
    final t = transfers[id];
    if (t == null) return;
    if (!['已完成', '已拒绝'].contains(t['state'])) {
      t['state'] = {
        'accept': '传输中',
        'reject': '已拒绝',
        'pause': '已暂停',
        'resume': '等待接收',
      }[op];
      if (result['next_offset'] != null) t['offset'] = result['next_offset'];
    }
    changed();
  }

  Future<void> toggleHost(String method, bool value) async {
    if (!ready || !isSessionHost) {
      throw const RpcFailure('FORBIDDEN', '仅当前被控设备可以调整此项设置');
    }
    final current = sid;
    await active(method, {'enabled': value});
    if (current != sid) return;
    if (method == 'mute.set') {
      mute = value;
    } else {
      mask = value;
    }
    changed();
  }

  void _handle(NodeEvent e) {
    final p = e.data;
    final id = p['sid'] as String?;
    switch (e.method) {
      case 'guest.reconnecting':
      case 'guest.reconnected':
        if (authenticated && isGuest) {
          final reconnecting = e.method == 'guest.reconnecting';
          if (_guestReconnecting != reconnecting) {
            _guestReconnecting = reconnecting;
            changed();
          }
        }
        return;
      case 'node.exit':
      case 'signal.closed':
        _recordSession(
          e.method == 'node.exit' ? SessionTrace.nodeExited : SessionTrace.signalingLost,
          reason: p['reason'],
        );
        if (identity != null) {
          error = p['reason']?.toString() ?? '服务连接已中断';
          final recover = signedIn && _restoreEnabled && !_signingOut;
          unawaited(
            _handleIdentityLoss(
              recover: recover,
              sessionsEnded: e.method == 'signal.closed',
            ),
          );
        }
        return;
      case 'pairing.mismatch':
        alert('这台设备的身份已变化，连接已停止。', kind: NoticeKind.error);
        return;
      case 'presence':
        final device = devices
            .where((d) => d['device_id'] == p['device_id'])
            .firstOrNull;
        if (device == null) {
          if (authenticated) {
            unawaited(
              refresh().catchError(
                (Object e) => alert(userActionError(e), kind: NoticeKind.error),
              ),
            );
          }
        } else {
          device['presence'] = p['state'];
          changed();
        }
        return;
      case 'session.incoming_failed':
        if (id != null && p['role'] == 'host' && !_closedSids.contains(id)) {
          _rememberClosed(id);
          alert(
            p['reason'] == 'host_screen_permission'
                ? '本机无法共享屏幕，请检查屏幕录制权限和显示器，再让对方重新连接。'
                : '本机暂时无法接受远控，请检查连接状态后重试。',
            kind: NoticeKind.error,
          );
        }
        return;
      case 'session.invited':
        if (id == null ||
            !signalingOnline ||
            !(_incomingIntent ?? allowIncoming) ||
            _closedSids.contains(id) ||
            ready ||
            connecting ||
            (config.bidirectional && p['role'] != 'host')) {
          return;
        }
        final directAccount =
            config.bidirectional &&
            signedIn &&
            p['same_account'] == true &&
            p['grant_id'] == null;
        if (directAccount && p['approval_policy'] == 'ask') {
          // An older local node can emit Ask even for a verified account device.
          unawaited(_answerVerifiedAccountInvite(id, p));
          return;
        }
        if (directAccount &&
            p['capability'] != null &&
            p['approval_policy'] != 'auto') {
          // Dedicated account tools never fall through to the assistance
          // dialog. Missing or unsupported approval metadata isn't authority
          // to proceed; reject the exact pending invite without broadening it.
          _rememberClosed(id);
          unawaited(
            _declineVerifiedAccountInvite(id, p).catchError((Object _) {}),
          );
          alert('对方没有提供可验证的工具连接，请更新两端后重试。', kind: NoticeKind.error);
          return;
        }
        if (p['approval_policy'] == 'auto' && config.bidirectional) {
          final granted = p['granted_scopes'];
          final requested = p['scopes'];
          final tool = p['capability'];
          final toolScopes = capabilityScopes[tool];
          final eligible =
              directAccount &&
              p['peer_id'] is String &&
              granted is List &&
              requested is List &&
              granted.isNotEmpty &&
              granted.every(requested.contains) &&
              (tool == null
                  ? granted.contains('view') &&
                        granted.every(autoScopes.contains)
                  : accountCapabilities.contains(tool) &&
                        toolScopes != null &&
                        granted.every(toolScopes.contains) &&
                        requested.every(toolScopes.contains) &&
                        (!granted.contains('input') ||
                            autoScopes.contains('input')));
          if (!eligible) {
            _rememberClosed(id);
            unawaited(
              call('disconnect', {
                'sid': id,
                'generation': 1,
              }).catchError((Object _) => <String, dynamic>{}),
            );
            alert('本次连接超出本机允许的范围，已中止', kind: NoticeKind.error);
            return;
          }
          _resetSession();
          sid = id;
          peer = p['peer_id'] as String;
          _pendingPeerKey = p['peer_key'] as String?;
          sessionRole = 'host';
          sessionAttempt++;
          sessionCapability = tool as String?;
          peerDisplayName = p['peer_name'] as String?;
          inboundStarted = DateTime.now();
          scopes = Set<String>.from(granted);
          approvedScopes.addAll(scopes);
          connecting = true;
          invite = null;
        } else {
          invite = {...p};
        }
        changed();
        return;
      case 'session.invite_cancelled':
        if (id != null && invite?['sid'] == id) {
          invite = null;
          _rememberClosed(id);
          if (sid == id && !ready) _resetSession();
          changed();
        }
        return;
    }
    if (id == null ||
        (p.containsKey('generation') && p['generation'] != 1) ||
        _closedSids.contains(id)) {
      return;
    }
    if (sid != id && !(sid == null && connecting)) return;
    if (config.bidirectional &&
        {'session.ready', 'session.closed'}.contains(e.method) &&
        p['role'] != sessionRole) {
      return;
    }
    sid = id;
    switch (e.method) {
      case 'session.closed':
        _recordSession(SessionTrace.closed, reason: p['reason']);
        final expiredProjection =
            viewingMobile && !ready && p['reason'] == 'expired';
        final usbUnavailable =
            sessionCapability == 'usb' &&
            !ready &&
            const {
              'unsupported',
              'peer closed or declined',
            }.contains(p['reason']);
        final endedMessage = usbUnavailable
            ? 'USB 工具不可用。请确认对端软件支持且已启用 USB 工具。'
            : expiredProjection
            ? '观看请求已过期。请打开手机上的筝序后重试，并留意系统共享提示。'
            : _disconnectMessage(p);
        if (!isSessionHost) {
          if ((peer, sessionCapability) case (
            final String device,
            final String capability,
          )) {
            _toolEnd = (sessionAttempt, device, capability, endedMessage);
          }
        }
        final prompt = !ready && !isSessionHost && p['reason'] == 'occupied'
            ? _handoffPrompt : null;
        final nonce = p['handoff_nonce'];
        _rememberClosed(id);
        _resetSession();
        if (prompt != null && nonce is String) {
          unawaited(prompt(nonce));
          break;
        }
        alert(
          endedMessage,
          kind: switch (p['reason']) {
            'user' || 'peer closed or declined' => NoticeKind.info,
            'ice_failed' ||
            'media_capture_failed' ||
            'format_mismatch' ||
            'transport' ||
            'signaling closed' => NoticeKind.error,
            _ => NoticeKind.warning,
          },
        );
        break;
      case 'dtls.verified':
        proof = {...p};
        break;
      case 'engine':
        if (p['type'] == 'start') {
          scopes = scopes.intersection(
            Set<String>.from(p['payload']['scopes']),
          );
        } else if (p case {
          'type': 'ready',
          'payload': {'actual_format': final Obj format},
        }) {
          negotiatedVideoFormat = {...format};
        } else {
          return;
        }
        break;
      case 'session.input_degraded':
      case 'session.permissions.changed':
        if (p['role'] != null && p['role'] != sessionRole) return;
        final degraded =
            !isSessionHost && p['reason'] == 'host_input_permission';
        if (degraded) {
          _recordSession(SessionTrace.inputDegraded, reason: 'host_input_permission');
          inputDegradedReason = 'host_input_permission';
        }
        if (e.method == 'session.permissions.changed' && ready) {
          try {
            _effective(p);
            if (!degraded && scopes.contains('input')) {
              inputDegradedReason = null;
              _inputNoticeDismissed = false;
            }
          } on RpcFailure {
            // Older peers may send the degradation reason without a grant snapshot.
            if (!degraded) return;
          }
        }
        break;
      case 'capture.changed':
        if (p['settings'] case final Obj settings) capture = {...settings};
        break;
      case 'session.display_capabilities':
        if (!ready) return;
        _displayCapabilities(p);
        break;
      case 'media.profile.result':
        _profileReply?.cancel();
        _profileReply = null;
        final ok = p['applied'] == true;
        if (ok && p['profile'] is Obj) {
          appliedRemoteProfile = {...p['profile']};
          appliedBitrateMode = p['bitrate_mode'] as String?;
        }
        final reason = p['reason']?.toString() ?? '';
        profileSwitchError = ok
            ? null
            : switch (reason) {
                _ when reason.contains('privacy') => '请先关闭主机防窥，或等待上一次切换完成。',
                _ when reason.contains('CONFLICT') => '主机仍在处理上一次切换，请稍后再试。',
                _ when reason.contains('screen source') =>
                  '本场使用演示画面，请在主机开启真实屏幕采集。',
                _
                    when reason.contains('negotiated') ||
                        reason.contains('signed invitation') =>
                  '本场没有协商该档位，请重新连接后再试。',
                _ => '当前屏幕或编码器暂不能应用此档位。',
              };
        changed();
        alert(
          ok ? '画质已切换' : profileSwitchError!,
          kind: ok ? NoticeKind.success : NoticeKind.warning,
        );
        return;
      case 'ports.changed':
        if (!ready || !sessionExtensions.contains('ports')) return;
        final pending = (p['rules'] as List? ?? const [])
            .whereType<Map>()
            .where((r) => r['state'] == 'awaiting_local')
            .map((r) => r['rule_id'])
            .whereType<String>()
            .toSet();
        final hasNew = pending.difference(_pendingPortRequests).isNotEmpty;
        _pendingPortRequests = pending;
        if (hasNew) alert('对方申请端口映射，请在「端口映射」中确认', kind: NoticeKind.access);
        return;
      case 'usb.changed':
        if (ready && sessionExtensions.contains('usb') && p['request'] is Map) {
          alert('对方申请使用 USB 设备，请在「外设管理」中确认', kind: NoticeKind.access);
        }
        return;
      case 'seamless.changed':
        if (!ready ||
            !scopes.contains('seamless') ||
            !sessionExtensions.contains('rd.seamless.v1')) {
          return;
        }
        if (isSessionHost) unawaited(_refreshSeamless(id));
        toolEvents.add(e);
        break;
      case 'terminal.changed':
        if (!ready ||
            !scopes.contains('terminal') ||
            !sessionExtensions.contains('rd.term.v1')) {
          return;
        }
        terminalStatus = {...p};
        toolEvents.add(e);
        break;
      case 'terminal.output':
      case 'terminal.end':
        if (ready &&
            scopes.contains('terminal') &&
            sessionExtensions.contains('rd.term.v1')) {
          toolEvents.add(e);
        }
        return;
      case 'gamepad.status':
        if (!ready ||
            !sessionExtensions.contains('avinput') ||
            !scopes.contains('input')) {
          return;
        }
        gamepadStatus = {...p};
        break;
      case 'mic.status':
        micStatus = {...p};
        break;
      case 'session.ready':
        _projectionDeadline?.cancel();
        if (p['capability'] != sessionCapability) {
          _recordSession(SessionTrace.connectFailed, reason: 'capability_mismatch');
          unawaited(disconnect().catchError((_) {}));
          alert('会话用途与请求不一致，连接已停止。', kind: NoticeKind.error);
          return;
        }
        sessionExtensions = (p['extensions'] as List? ?? [])
            .whereType<String>()
            .toSet();
        if (p['scopes'] case final List granted) {
          scopes = scopes.intersection(granted.whereType<String>().toSet());
        }
        if (_pendingPeerKey case final String key when proof['sid'] == id) {
          if (peer case final String id) _knownPeer[id] = key;
          _pendingPeerKey = null;
        }
        _displayCapabilities(p);
        if (p['input_target'] case final Obj target) inputTarget = {...target};
        if (p['capture'] case final Obj settings) capture = {...settings};
        if (!ready) {
          clipboardSync =
              config.source == 'screen' &&
              (canSend('clipboard') || canReceive('clipboard'));
        }
        if (!ready) {
          // T068 reports effective grants in engine.start and session.ready.
          // The validated snapshot retains the original grant for later recovery.
          final snapshot = p['permissions'];
          final effective = snapshot is Obj
              ? snapshot['effective_scopes']
              : null;
          if (snapshot is Obj &&
              effective is List &&
              setEquals(scopes, effective.whereType<String>().toSet())) {
            try {
              _effective(snapshot);
              approvedScopes.retainAll(snapshot['approved_scopes'] as List);
            } on RpcFailure {
              permissionControlsReady = false;
            }
          }
          if (!permissionControlsReady) {
            approvedScopes
              ..clear()
              ..addAll(scopes);
          }
          if (isSessionHost && sessionCapability == null) {
            inboundStarted = DateTime.now();
            unawaited(_readHostState(id, readGrants: !permissionControlsReady));
          }
        }
        ready = true;
        connecting = false;
        path = _readPath(p['path']);
        _recordSession(SessionTrace.ready, rtt: path['rtt_ms']);
        break;
      case 'session.stats':
        stats = {...p};
        if (p.containsKey('path')) path = _readPath(p['path']);
        final now = _sessionTrace.elapsedMs();
        if (now >= _nextTraceSample) {
          _nextTraceSample = now + 2000;
          _recordSession(SessionTrace.pathSample, rtt: path['rtt_ms']);
        }
        break;
      case 'media.renderer':
        if (!ready || p['kind'] != 'video' || p['active'] is! bool) return;
        nativeVideoActive = p['active'] as bool;
        androidProjectionFrames =
            p['transport'] == 'rd.projection.jpeg.v1' && p['active'] == false;
        break;
      case 'media.preview':
        if (ready && !isSessionHost) {
          try {
            preview.value = Preview(
              id,
              p['frame_id'] as int,
              base64Decode(p['data'] as String),
              p['width'] as int?,
              p['height'] as int?,
            );
          } on FormatException {
            alert('节点返回了无效的图像', kind: NoticeKind.error);
          }
        }
        return;
      case 'media.pcm':
        if (ready &&
            !isSessionHost &&
            scopes.contains('audio') &&
            sound.hasListener) {
          sound.add(base64Decode(p['data'] as String));
        }
        return;
      case 'clipboard.changed':
        if (ready && canReceive('clipboard')) _clip(p['text'] as String, true);
        return;
      case 'input.state':
        inputEcho = {...p};
        break;
      case 'input.absolute':
      case 'input.wheel':
      case 'input.motion':
        inputEcho = {...p};
        break;
      case 'file.offered':
        alert('收到文件「${p['name']}」，请在文件面板确认', kind: NoticeKind.file);
        transfers[p['file_id']] = {
          ...p,
          'inbound': true,
          'state': '待审批',
          'offset': transfers[p['file_id']]?['offset'] ?? 0,
        };
        break;
      case 'file.paused':
        final upload = transfers.putIfAbsent(
          p['file_id'],
          () => {'inbound': false},
        );
        upload['state'] = '已暂停';
        upload['pause_reason'] = p['reason'];
        break;
      case 'file.progress':
        final t = transfers.putIfAbsent(p['file_id'], () => {'inbound': false});
        t['offset'] = p['next_offset'];
        if (t['state'] != '已暂停') t['state'] = '传输中';
        break;
      case 'file.result':
      case 'file.received':
        final t = transfers.putIfAbsent(p['file_id'], () => {});
        t.addAll(p);
        t['state'] = p['status'] == 'rejected'
            ? '已拒绝'
            : (p['status'] == 'failed' ? '失败' : '已完成');
        break;
      default:
        return;
    }
    changed();
  }

  void _rememberClosed(String id) {
    _closedSids.add(id);
    if (_closedSids.length > 64) _closedSids.remove(_closedSids.first);
  }

  Future<void> _detach({required bool guest}) async {
    final n = _node, events = _sub;
    _node = null;
    _sub = null;
    await events?.cancel();
    if (n != null) await _closeIdentity(n, guest);
  }

  Future<void> logout({bool forgetDevice = false}) async {
    final node = _node;
    if (_signingOut) return;
    _signingOut = true;
    try {
      if (node != null && signedIn) {
        try {
          await node.call('logout', {'forget_device': forgetDevice});
        } on RpcFailure catch (e) {
          // Older nodes have no session cache and only support transport close.
          if (!e.message.contains('unknown method') &&
              e.code != 'METHOD_NOT_FOUND') {
            rethrow;
          }
        }
        if (!identical(node, _node)) return;
      }
      config.password = '';
      await disconnectIdentity();
    } finally {
      _signingOut = false;
    }
  }

  Future<void> _handleIdentityLoss({
    required bool recover,
    required bool sessionsEnded,
  }) async {
    final attempt = _identityAttempt + 1;
    try {
      await disconnectIdentity(keepError: true, recoverAccount: recover);
    } catch (_) {
      if (_disposed || attempt != _identityAttempt) return;
      // The node emits signal.closed only after ending all sessions and
      // disabling incoming access. A pipe/protocol failure alone gives us
      // no such confirmation when closing the old transport also fails.
      if (!sessionsEnded) {
        _recovery = AccountRecovery.idle;
        _cachedAccountEmail = null;
        error = '旧连接未能安全关闭，请重新启动客户端后登录。';
        changed();
        return;
      }
    }
    if (recover && attempt == _identityAttempt) _retryRestore();
  }

  // Transport shutdown preserves the account cache across sleep and process exit.
  Future<void> disconnectIdentity({
    bool keepError = false,
    bool recoverAccount = false,
  }) async {
    _cachedAccountEmail = recoverAccount
        ? (identity?['email'] as String? ?? config.email)
        : null;
    _recovery = recoverAccount ? AccountRecovery.offline : AccountRecovery.idle;
    _stopRestoreRetry();
    _restoring = false;
    final cleanup = cancelLoginChallenge();
    final stamp = ++_epoch;
    ++_identityAttempt;
    final wasGuest = authenticated && isGuest;
    guestStarting = false;
    _guestReconnecting = false;
    busy = true;
    invite = null;
    _incoming = false;
    sameAccountApproval = 'ask';
    autoScopes = {'view'};
    _incomingIntent = null;
    identity = null;
    _clearTools();
    desktopSettings = {};
    _names = null;
    _aliases = {};
    _knownPeer.clear();
    devices = [];
    wakeJobs = {};
    _resetSession();
    transferHistory.clear();
    lastSessionPath = {};
    openFilesOnConnect = false;
    openToolOnConnect = null;
    if (!keepError) error = null;
    changed();
    try {
      await Future.wait([cleanup, _detach(guest: wasGuest)]);
    } finally {
      if (stamp == _epoch) {
        busy = false;
        changed();
      }
    }
  }

  @override
  void dispose() {
    _projectionDeadline?.cancel();
    _profileReply?.cancel();
    _disposed = true;
    _clearTools();
    _stopRestoreRetry();
    unawaited(cancelLoginChallenge());
    for (final timer in _mailCooldowns.values) {
      timer.cancel();
    }
    registrationMailChanges.dispose();
    _inputLease?.cancel();
    ++_epoch;
    ++_identityAttempt;
    unawaited(_detach(guest: authenticated && isGuest));
    unawaited(notices.close());
    unawaited(sound.close());
    unawaited(toolEvents.close());
    preview.dispose();
    super.dispose();
  }
}
