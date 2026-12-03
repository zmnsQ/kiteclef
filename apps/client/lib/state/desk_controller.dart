import '../rpc/native_media.dart';
import 'device_names.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../rpc/node_rpc_client.dart';

typedef NodeStarter = Future<NodeTransport> Function(NodeConfig);
const allScopes = [
  'view',
  'audio',
  'input',
  'clipboard.read',
  'clipboard.write',
  'file.read',
  'file.write',
];
const requestableScopes = [...allScopes, 'terminal', 'seamless'];
const scopeNames = {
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

class DeskController extends ChangeNotifier {
  DeskController({NodeStarter? starter, NodeConfig? initial})
    : start = starter ?? NodeRpcClient.start,
      config = initial ?? NodeConfig.local();
  final NodeStarter start;
  final NodeConfig config;
  NodeTransport? _node;
  NodeTransport? _challengeNode;
  Obj? loginChallenge;
  int? verificationRetryAfter;
  bool _restoreEnabled = false, _restoring = false, _signingOut = false;
  Timer? _restoreTimer;
  int _restoreDelay = 2;
  bool get awaitingRestore => _restoreTimer != null;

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
    await _establish(guest: false, restore: true);
    if (!_disposed && attempt == _identityAttempt && !authenticated) {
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
  final notices = StreamController<String>.broadcast();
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
    prefs['desktop_settings'] = {
      ...?prefs['desktop_settings'] as Map?,
      key: value,
    };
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
  Obj? appliedRemoteProfile;
  void _displayCapabilities(Obj p) {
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

  bool get hasInbound => isSessionHost && sid != null && (ready || connecting);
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
  Obj stats = {}, path = {}, proof = {}, wakeJobs = {}, inputEcho = {};
  Obj lastSessionPath = {};
  final transfers = <String, Obj>{};
  final clips = <Obj>[];
  String? sid, peer;
  Set<String> sessionExtensions = {};
  Set<String> _pendingPortRequests = {};
  Obj micStatus = {};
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
  bool get isGuest => !signedIn;
  bool guestStarting = false;
  bool _guestReconnecting = false;
  bool get guestReconnecting => authenticated && isGuest && _guestReconnecting;
  bool get signalingOnline => authenticated && !guestReconnecting;
  String? guestError;
  int _identityAttempt = 0;
  bool get _hasVisit => invite != null || sid != null || connecting;
  String? sessionRole;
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
        invite?['peer_id'] == device) {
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

  void alert(String msg) {
    if (!_disposed) notices.add(msg);
  }

  void changed() {
    if (!_disposed) notifyListeners();
  }

  void _resetSession() {
    inputDegradedReason = null;
    _inputNoticeDismissed = false;
    openToolOnConnect = null;
    openFilesOnConnect = false;
    sessionRole = null;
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
    seamlessStatus = {};
    terminalStatus = {};
    preview.value = null;
    nativeVideoActive = null;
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
    var installed = false;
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
        if (installed) {
          if (identical(_node, node)) _handle(event);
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
      if (restore && me['restored'] != true) {
        _stopRestoreRetry();
        return;
      }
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
      _readIncomingPolicy(me);
      if (!guest) _stopRestoreRetry();
      identity = me;
      if (restore && me['email'] is String) config.email = me['email'];
      _guestReconnecting = false;
      devices = directory;
      _names = guest ? null : DeviceNames(config);
      _refreshDeviceNames();
      guestError = null;
      for (final event in pending) {
        _handle(event);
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
        } else if (e is RpcFailure &&
            !e.message.contains('unknown method') &&
            const {
              'UNAVAILABLE',
              'OFFLINE',
              'CLOSED',
              'TIMEOUT',
            }.contains(e.code)) {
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
  Future<void> setIncomingPolicy({String? approval, Set<String>? scopes}) =>
      _setIncoming(approval: approval, permissions: scopes);

  Future<void> _setIncoming({
    bool? enabled,
    String? approval,
    Set<String>? permissions,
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
    if ((enabled == null || enabled == allowIncoming) &&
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
        if (permissions != null)
          'auto_scopes': allScopes.where(permissions.contains).toList(),
      });
      if (stamp != _epoch) return;
      if (result['enabled'] is! bool ||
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

  Future<Obj> call(String m, [Obj p = const {}]) {
    final node = _node;
    if (m == 'assist.create' && guestReconnecting) {
      return Future.error(const RpcFailure('OFFLINE', '协助服务正在重连'));
    }
    if (node == null) return Future.error(const RpcFailure('CLOSED', '请先登录节点'));
    return node.call(m, p);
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
  }) async {
    if (!signedIn && approval == null) {
      throw const RpcFailure('UNAUTHENTICATED', '请先登录再发起远控');
    }
    if (connecting || ready || (invite != null && approval == null)) {
      throw const RpcFailure('CONFLICT', '请先完成当前连接或审批');
    }
    final knownKey = paired(device);
    if (knownKey != null && key != null && knownKey != key) {
      throw const RpcFailure('IDENTITY_MISMATCH', '这台设备的身份已变化，连接已停止。');
    }
    if (approval != null &&
        config.bidirectional &&
        (!allowIncoming ||
            _incomingIntent == false ||
            invite?['sid'] != approval)) {
      throw const RpcFailure('FORBIDDEN', '此访问请求已失效');
    }
    final epoch = _epoch;
    final expectedRole = approval == null ? 'viewer' : 'host';
    sessionRole = expectedRole;
    if (approval != null) {
      peerDisplayName = invite?['peer_name'] as String?;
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
    scopes = {...grants};
    approvedScopes.addAll(grants);
    proof = {};
    _displayCapabilities({});
    appliedRemoteProfile = null;
    error = null;
    if (approval != null) sid = approval;
    changed();
    try {
      final res = await call(approval == null ? 'connect' : 'approve', {
        'peer_id': device,
        'pinned_key': ?key,
        'scopes': grants.toList(),
        'preferred': mode,
        'allow_fallback': fallback,
        'sid': ?approval,
        'grant_id': ?grantId,
      });
      if (epoch != _epoch || _closedSids.contains(res['sid'])) return;
      if (config.bidirectional && res['role'] != expectedRole) {
        throw const RpcFailure('INVALID_MESSAGE', '会话方向与请求不符');
      }
      sid = res['sid'] as String;
      invite = null;
    } catch (e) {
      if (epoch == _epoch) _resetSession();
      if (e is RpcFailure && e.code == 'IDENTITY_MISMATCH') {
        throw const RpcFailure('IDENTITY_MISMATCH', '这台设备的身份已变化，连接已停止。');
      }
      rethrow;
    } finally {
      changed();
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

  Future<void> disconnect() async {
    final id = sid;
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
        if (identity != null) {
          error = p['reason']?.toString() ?? '信令已断开，请重新登录';
          final recover = signedIn && _restoreEnabled && !_signingOut;
          final attempt = _identityAttempt + 1;
          unawaited(
            disconnectIdentity(keepError: true).then((_) {
              if (recover && attempt == _identityAttempt) _retryRestore();
            }),
          );
        }
        return;
      case 'pairing.mismatch':
        alert('这台设备的身份已变化，连接已停止。');
        return;
      case 'presence':
        final device = devices
            .where((d) => d['device_id'] == p['device_id'])
            .firstOrNull;
        if (device == null) {
          if (authenticated) {
            unawaited(
              refresh().catchError((Object e) => alert(userActionError(e))),
            );
          }
        } else {
          device['presence'] = p['state'];
          changed();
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
        if (p['approval_policy'] == 'auto' && config.bidirectional) {
          final granted = p['granted_scopes'];
          final requested = p['scopes'];
          final eligible =
              signedIn &&
              p['same_account'] == true &&
              p['grant_id'] == null &&
              sameAccountApproval == 'auto' &&
              p['peer_id'] is String &&
              granted is List &&
              granted.contains('view') &&
              requested is List &&
              granted.every(
                (v) => autoScopes.contains(v) && requested.contains(v),
              );
          if (!eligible) {
            _rememberClosed(id);
            unawaited(
              call('disconnect', {
                'sid': id,
                'generation': 1,
              }).catchError((Object _) => <String, dynamic>{}),
            );
            alert('本次连接超出本机允许的范围，已中止');
            return;
          }
          _resetSession();
          sid = id;
          peer = p['peer_id'] as String;
          _pendingPeerKey = p['peer_key'] as String?;
          sessionRole = 'host';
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
        _rememberClosed(id);
        _resetSession();
        alert(_disconnectMessage(p));
        break;
      case 'dtls.verified':
        proof = {...p};
        break;
      case 'engine':
        if (p['type'] == 'start') {
          scopes = scopes.intersection(
            Set<String>.from(p['payload']['scopes']),
          );
        } else {
          return;
        }
        break;
      case 'session.input_degraded':
      case 'session.permissions.changed':
        if (p['role'] != null && p['role'] != sessionRole) return;
        final degraded =
            !isSessionHost && p['reason'] == 'host_input_permission';
        if (degraded) inputDegradedReason = 'host_input_permission';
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
        if (p['applied'] == true && p['profile'] is Obj) {
          appliedRemoteProfile = {...p['profile']};
          changed();
        }
        alert(p['applied'] == true ? '画质已切换' : '当前屏幕或编码器暂不能应用此档位');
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
        if (hasNew) alert('对方申请端口映射，请在「端口映射」中确认');
        return;
      case 'usb.changed':
        if (ready && sessionExtensions.contains('usb') && p['request'] is Map) {
          alert('对方申请使用 USB 设备，请在「外设管理」中确认');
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
      case 'mic.status':
        micStatus = {...p};
        break;
      case 'session.ready':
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
          if (isSessionHost) {
            inboundStarted = DateTime.now();
            unawaited(_readHostState(id, readGrants: !permissionControlsReady));
          }
        }
        ready = true;
        connecting = false;
        path = _readPath(p['path']);
        break;
      case 'session.stats':
        stats = {...p};
        if (p.containsKey('path')) path = _readPath(p['path']);
        break;
      case 'media.renderer':
        if (!ready || p['kind'] != 'video' || p['active'] is! bool) return;
        nativeVideoActive = p['active'] as bool;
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
            alert('节点返回了无效的图像');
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
        alert('收到文件「${p['name']}」，请在文件面板确认');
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

  // Transport shutdown preserves the account cache across sleep and process exit.
  Future<void> disconnectIdentity({bool keepError = false}) async {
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
    await Future.wait([cleanup, _detach(guest: wasGuest)]);
    if (stamp == _epoch) {
      busy = false;
      changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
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
