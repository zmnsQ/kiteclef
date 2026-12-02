import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import '../core/native/native_bridge.dart';
import '../core/protocol/mobile_client.dart';
import '../session/rtc_session.dart';

String friendly(Object e) {
  if (e is ProtocolException) {
    return const {
          'UNAUTHENTICATED': '账号或密码错误，或登录已过期',
          'FORBIDDEN': '本次操作未获授权，协助码可能已失效',
          'DEVICE_OFFLINE': '设备已离线',
          'CONFLICT': '信息已变更，请刷新后重试',
          'RATE_LIMITED': '操作过于频繁，请稍后再试',
          'NOT_FOUND': '没有找到设备或服务',
          'EXPIRED': '授权已过期',
          'CAPABILITY_UNAVAILABLE': '当前设备尚不支持此操作',
          'UNAVAILABLE': '服务暂时不可用',
        }[e.code] ??
        e.code;
  }
  if (e is SocketException ||
      e is TimeoutException ||
      e is HandshakeException) {
    return '无法连接服务，请检查网络、地址及证书';
  }
  if (e is PlatformException) return e.message ?? '系统功能暂时不可用';
  if (e is FormatException) return '输入格式或服务响应有误，请检查后重试';
  return e.toString().replaceFirst('Bad state: ', '');
}

const scopeNames = {
  'view': '观看屏幕',
  'audio': '声音',
  'input': '键鼠',
  'clipboard.read': '发送剪贴板',
  'clipboard.write': '接收剪贴板',
  'file.read': '发送文件',
  'file.write': '接收文件',
  'terminal': '远程终端',
};

const _desktopScopes = [
  'view',
  'audio',
  'input',
  'clipboard.read',
  'clipboard.write',
  'file.read',
  'file.write',
];

const _buildControlUrl = String.fromEnvironment('CONTROL_URL');

class Account extends ChangeNotifier {
  MobileClient? api;
  DeviceIdentity? identity;
  SignalConnection? socket;
  RtcSession? session;
  List<Json> devices = [];
  String server = _buildControlUrl.trim().isEmpty
      ? 'https://remote.zmns.tech/v1'
      : _buildControlUrl.trim();
  String email = '', name = '', notice = '';
  Json? code, wake;
  bool online = false, refreshing = false, connecting = false;
  final _early = <Json>[];
  StreamSubscription<Json>? sub;
  Timer? _retry, _wakeTimer;
  String? _pendingSid;
  Completer<void>? _cancelApproval;
  Future<bool> Function(
    String name,
    List<String> scopes,
    Future<void> withdrawn,
  )?
  approve;
  void _withdraw() {
    final c = _cancelApproval;
    if (c != null && !c.isCompleted) c.complete();
  }

  void Function(RtcSession)? opened;
  Future<void> _stored = Future.value();
  String? _accountNamespace;
  String get namespace =>
      _accountNamespace ??
      sha256
          .convert(utf8.encode('${api!.server}|${api!.accountId}'))
          .toString();
  String scoped(String key) => 'mobile.$namespace.$key';
  Future<void> remember(String key, String? value) {
    _stored = _stored
        .catchError((Object _) {})
        .then(
          (_) => value == null
              ? NativeBridge.deleteSecret(key)
              : NativeBridge.writeSecret(key, value),
        );
    return _stored;
  }

  Future<Json?> read(String key) async {
    final raw = await NativeBridge.readSecret(key);
    return raw == null ? null : jsonDecode(raw) as Json;
  }

  Future<void> restore() async {
    final cfg = await read('mobile.last');
    final savedServer = cfg?['server'];
    if (cfg == null || savedServer is! String || savedServer.trim().isEmpty) {
      return;
    }
    server = savedServer.trim();
    email = cfg['email'];
    name = cfg['name'];
    final token = await read('mobile.${cfg['ns']}.tokens');
    if (token == null) return;
    final client = MobileClient(Uri.parse(server));
    client.restoreTokens(token);
    await _enter(client);
  }

  Future<void> login({
    required String endpoint,
    required String user,
    required String password,
    required String deviceName,
    bool register = false,
    String? inviteCode,
  }) async {
    if (deviceName.trim().isEmpty || !user.contains('@') || password.isEmpty) {
      throw const FormatException();
    }
    final uri = Uri.parse(endpoint.trim()), client = MobileClient(uri);
    try {
      if (register) {
        await client.registerAccount(
          user.trim(),
          password,
          inviteCode: inviteCode,
        );
      }
      await client.login(user.trim(), password);
      server = endpoint.trim();
      email = user.trim();
      name = deviceName.trim();
      await _enter(client);
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  Future<void> _enter(MobileClient client) async {
    api = client;
    _accountNamespace = sha256
        .convert(utf8.encode('${client.server}|${client.accountId}'))
        .toString();
    final ns = namespace,
        tokenKey = 'mobile.$ns.tokens',
        pinKey = 'mobile.$ns.pins';
    try {
      final stored = await read(scoped('identity'));
      final device = stored == null
          ? await DeviceIdentity.generate()
          : await DeviceIdentity.restore(stored);
      if (stored == null) {
        await remember(scoped('identity'), jsonEncode(device.toJson()));
      }
      final pins = await read(pinKey);
      if (pins != null) {
        client.trustedPeers.addAll(
          pins.map((k, v) => MapEntry(k, Json.from(v))),
        );
      }
      client.onPinsChanged = () {
        unawaited(
          remember(pinKey, jsonEncode(client.trustedPeers)).catchError((
            Object e,
          ) {
            setNotice('设备信任记录保存失败');
          }),
        );
      };
      client.onTokensChanged = (t) {
        if (t == null && identity != null && api == client) {
          unawaited(_sessionExpired(client));
        }
        unawaited(
          remember(tokenKey, t == null ? null : jsonEncode(t)).catchError((
            Object e,
          ) {
            setNotice('登录凭据保存失败');
          }),
        );
      };
      await client.ensureDevice(
        device,
        name: name,
        platform: Platform.isAndroid ? 'android' : 'ios',
      );
      devices = await client.listDevices();
      await remember(tokenKey, jsonEncode(client.tokens));
      await remember(
        'mobile.last',
        jsonEncode({'ns': ns, 'server': server, 'email': email, 'name': name}),
      );
      identity = device;
      await reconnect();
      notifyListeners();
    } catch (_) {
      identity = null;
      api = null;
      client.close();
      rethrow;
    }
  }

  void setNotice(String text) {
    notice = text;
    notifyListeners();
  }

  Future<void> reconnect() async {
    if (online || connecting || api == null || identity == null) return;
    connecting = true;
    final owner = api!;
    try {
      final s = await owner.openSignals(identity!);
      if (api != owner) {
        await s.close();
        return;
      }
      socket = s;
      online = true;
      notice = '';
      sub = s.frames.listen(
        (f) {
          unawaited(_frame(f).catchError((Object e) => setNotice(friendly(e))));
        },
        onError: (Object e) => setNotice(friendly(e)),
        onDone: () {
          if (socket != s) return;
          _withdraw();
          online = false;
          socket = null;
          session?.fail('信令连接已断开');
          notifyListeners();
          _scheduleRetry();
        },
      );
      await refresh();
    } catch (e) {
      setNotice(friendly(e));
      _scheduleRetry();
    } finally {
      connecting = false;
      notifyListeners();
    }
  }

  Future<void> _sessionExpired(MobileClient owner) async {
    if (api != owner) return;
    await logout();
    setNotice('登录已过期，请重新登录');
  }

  void _scheduleRetry() {
    _retry?.cancel();
    if (identity != null) _retry = Timer(const Duration(seconds: 8), reconnect);
  }

  Future<void> refresh() async {
    final a = api;
    if (a == null || refreshing) return;
    refreshing = true;
    try {
      final rows = await a.listDevices();
      if (a == api) {
        devices = rows;
        notifyListeners();
      }
    } finally {
      refreshing = false;
    }
  }

  Future<void> _frame(Json f) async {
    if (f['type'] == 'session.close' && f['sid'] == _pendingSid) _withdraw();
    if (f['type'] == 'presence') {
      final p = f['payload'];
      final index = devices.indexWhere((d) => d['device_id'] == p['device_id']);
      if (index >= 0) {
        devices[index] = {...devices[index], 'presence': p['state']};
        notifyListeners();
      } else {
        await refresh();
      }
      return;
    }
    if (f['type'] == 'session.invite') {
      final s = socket, owner = api;
      if (s == null || owner == null) return;
      if (session?.ended == false || _inviting) {
        await s.reject(f);
        return;
      }
      _inviting = true;
      _pendingSid = f['sid'];
      final canceled = Completer<void>();
      _cancelApproval = canceled;
      final deadline = Timer(
        DateTime.parse(f['payload']['expires_at']).difference(DateTime.now()),
        _withdraw,
      );
      try {
        final d = await owner.getDevice(f['from']);
        // Mobile OS grants screen viewing and explicit file/clipboard exchange.
        // Neither platform offers general injection into another app.
        final grants = (f['payload']['scopes'] as List)
            .cast<String>()
            .where(
              (g) => [
                'view',
                'audio',
                'file.read',
                'file.write',
                'clipboard.read',
                'clipboard.write',
              ].contains(g),
            )
            .toList();
        if (canceled.isCompleted || s != socket) return;
        final same = d['account_id'] == owner.accountId;
        if (!same &&
            !(await approve?.call(d['display_name'], grants, canceled.future) ??
                false)) {
          if (!canceled.isCompleted && s == socket) await s.reject(f);
          return;
        }
        if (canceled.isCompleted || s != socket) return;
        await _open(
          f,
          host: true,
          peerName: d['display_name'],
          accepted: grants,
        );
      } finally {
        deadline.cancel();
        _withdraw();
        _cancelApproval = null;
        _pendingSid = null;
        _early.clear();
        _inviting = false;
      }
    } else if (f['from'] != 'server') {
      if (session?.sid == f['sid']) {
        session!.signal(f);
      } else if (_inviting && _early.length < 64) {
        _early.add(f);
      }
    }
  }

  bool _inviting = false;
  Future<void> invite(Json peer, {Json? grant}) => _invite(
    peer,
    grant == null
        ? _desktopScopes
        : List<String>.from(grant['scopes'])
              .where(
                (scope) =>
                    _desktopScopes.contains(scope) || scope == 'terminal',
              )
              .toList(),
    grantId: grant?['grant_id'],
  );

  Future<void> inviteTerminal(Json peer) async {
    // v1 requires view for the RTC handshake. Keyboard, clipboard and file
    // access are separate permissions and are unnecessary for a terminal.
    try {
      await _invite(peer, const ['view', 'terminal']);
    } on ProtocolException catch (error) {
      if (error.code == 'INVALID_MESSAGE' ||
          error.code == 'CAPABILITY_UNAVAILABLE') {
        throw StateError('当前控制服务尚未支持远程终端');
      }
      if (error.code == 'FORBIDDEN') {
        throw StateError('此设备未授权远程终端');
      }
      rethrow;
    }
  }

  Future<void> _invite(
    Json peer,
    List<String> scopes, {
    String? grantId,
  }) async {
    if (_inviting || session?.ended == false) throw StateError('请先结束当前会话');
    final s = socket;
    if (s == null) throw StateError('正在连接信令服务，请稍后重试');
    _inviting = true;
    try {
      final f = await s.invite(
        peer['device_id'],
        formats: viewerFormats,
        scopes: scopes,
        grantId: grantId,
      );
      if (socket != s) return;
      await _open(f, host: false, peerName: peer['display_name']);
    } finally {
      _inviting = false;
      _early.clear();
    }
  }

  Future<void> _open(
    Json f, {
    required bool host,
    required String peerName,
    List<String>? accepted,
  }) async {
    final room = RtcSession(
      client: api!,
      socket: socket!,
      invite: f,
      host: host,
      peerName: peerName,
    );
    session?.removeListener(notifyListeners);
    session = room;
    room.addListener(notifyListeners);
    notifyListeners();
    opened?.call(room);
    for (final e in _early) {
      room.signal(e);
    }
    _early.clear();
    try {
      await room.start(accepted: accepted);
    } catch (e) {
      room.fail(friendly(e));
    }
  }

  Future<void> issue() async {
    code = await api!.issueAccessCode(
      identity!.id,
      scopes: [
        'view',
        'audio',
        'clipboard.read',
        'clipboard.write',
        'file.read',
        'file.write',
      ],
    );
    notifyListeners();
  }

  Future<void> redeem(String digits) async {
    if (!RegExp(r'^[0-9]{8}$').hasMatch(digits)) throw const FormatException();
    final grant = await api!.redeemAccessCode(digits, identity!.id);
    await invite(await api!.getDevice(grant['host_device_id']), grant: grant);
  }

  Future<void> wakeDevice(String id) async {
    final a = api!;
    wake = await a.wakeDevice(id);
    notifyListeners();
    _wakeTimer?.cancel();
    Future<void> poll() async {
      if (a != api || wake?['target_device_id'] != id) return;
      try {
        wake = await a.getWake(wake!['wake_id']);
        notifyListeners();
        if (['queued', 'sent'].contains(wake?['state'])) {
          _wakeTimer = Timer(const Duration(seconds: 2), poll);
        }
      } catch (e) {
        setNotice(friendly(e));
      }
    }

    _wakeTimer = Timer(const Duration(seconds: 2), poll);
  }

  Future<void> logout() async {
    if (api == null) return;
    _withdraw();
    final tokenKey = scoped('tokens');
    _retry?.cancel();
    _wakeTimer?.cancel();
    await session?.finish('已退出账号');
    session?.removeListener(notifyListeners);
    session = null;
    await sub?.cancel();
    final s = socket;
    socket = null;
    await s?.close();
    api?.close();
    await remember(tokenKey, null);
    identity = null;
    api = null;
    _accountNamespace = null;
    devices = [];
    code = null;
    wake = null;
    online = false;
    notice = '';
    notifyListeners();
  }
}
