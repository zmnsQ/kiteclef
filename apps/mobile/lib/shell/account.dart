import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import '../core/native/native_bridge.dart';
import '../core/native/device_name.dart';
import '../core/protocol/mobile_client.dart';
import '../session/rtc_session.dart';
import 'incoming_policy.dart';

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

const _buildControlUrl = String.fromEnvironment('CONTROL_URL');

class Account extends ChangeNotifier {
  Account({MobileClient Function(Uri)? clientFactory})
    : _makeClient = clientFactory ?? ((uri) => MobileClient(uri));

  final MobileClient Function(Uri) _makeClient;
  MobileClient? _authenticating;
  Json? loginChallenge;
  String _pendingEmail = '', _pendingName = '', _pendingServer = '';
  bool _deviceRegistered = false;
  final _androidNameUpdate = LegacyAndroidNameUpdate();
  Future<void>? _resuming;

  String _key(Uri endpoint, String owner) =>
      sha256.convert(utf8.encode('$endpoint|$owner')).toString();

  String _trustKey(MobileClient client, String user) =>
      'mobile.trust.${_key(client.server, user.trim().toLowerCase())}';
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
  String? _pendingSid, _pendingPeer;
  IncomingMode incomingMode = IncomingMode.disabled;
  int _policyRevision = 0;
  bool savingIncomingMode = false;

  Future<void> setIncomingMode(IncomingMode next) async {
    final owner = api;
    if (owner == null || savingIncomingMode || next == incomingMode) return;
    savingIncomingMode = true;
    // A policy change withdraws outstanding consent even while storage is busy.
    incomingMode = IncomingMode.disabled;
    _policyRevision++;
    _withdraw();
    final room = session;
    if (room?.host == true &&
        !room!.ended &&
        (next == IncomingMode.disabled || room.waitingForApproval)) {
      unawaited(room.finish('本机已关闭接收'));
    }
    notifyListeners();
    try {
      await remember(scoped('incoming'), jsonEncode({'mode': next.name}));
      if (api == owner) incomingMode = next;
    } finally {
      if (api == owner) {
        savingIncomingMode = false;
        notifyListeners();
      }
    }
  }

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
    // A new login may begin while a previous logout is still writing its vault records.
    await _stored.catchError((Object _) {});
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
    email = cfg['email'] as String? ?? '';
    name = cfg['name'] as String? ?? '';
    final ns = cfg['ns'];
    if (ns is! String || ns.isEmpty) return;
    final token = await read('mobile.$ns.tokens');
    if (token == null) return;
    final client = _makeClient(Uri.parse(server));
    try {
      client.restoreTokens(token);
      await _enter(client, restoredNamespace: ns);
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  Future<Json> registrationInstance(String endpoint) async {
    final client = _makeClient(Uri.parse(endpoint.trim()));
    try {
      return await client.instance();
    } finally {
      client.close();
    }
  }

  Future<int> requestRegistrationCode(
    String endpoint,
    String email, {
    String? inviteCode,
  }) async {
    final client = _makeClient(Uri.parse(endpoint.trim()));
    try {
      final response = await client.issueRegistrationEmailCode(
        email,
        inviteCode: inviteCode,
      );
      return response['retry_after'] as int;
    } finally {
      client.close();
    }
  }

  Future<void> login({
    required String endpoint,
    required String user,
    required String password,
    required String deviceName,
    bool register = false,
    String? inviteCode,
    String? emailCode,
  }) async {
    if (deviceName.trim().isEmpty || !user.contains('@') || password.isEmpty) {
      throw const FormatException();
    }
    cancelLoginChallenge();
    final client = _makeClient(Uri.parse(endpoint.trim()));
    final address = user.trim(), device = deviceName.trim();
    _authenticating = client;
    try {
      if (register) {
        final created = await client.registerAccount(
          address,
          password,
          inviteCode: inviteCode,
          emailCode: emailCode,
        );
        if (client != _authenticating) return;
        if (created['refresh_token'] != null) {
          await _completeLogin(
            client,
            created,
            endpoint.trim(),
            address,
            device,
          );
          return;
        }
      }
      final trust = await read(_trustKey(client, address));
      final response = await client.login(
        address,
        password,
        trustToken: trust?['trust_token'] as String?,
        deviceName: device,
      );
      if (client != _authenticating) return;
      if (response['mfa_required'] == true) {
        _pendingEmail = address;
        _pendingServer = endpoint.trim();
        _pendingName = device;
        loginChallenge = response;
        notifyListeners();
        return;
      }
      await _completeLogin(client, response, endpoint.trim(), address, device);
    } catch (_) {
      if (_authenticating == client) _authenticating = null;
      client.close();
      rethrow;
    }
  }

  void cancelLoginChallenge() {
    final hadChallenge = loginChallenge != null;
    _authenticating?.close();
    _authenticating = null;
    loginChallenge = null;
    _pendingEmail = _pendingName = _pendingServer = '';
    if (hadChallenge) notifyListeners();
  }

  Future<Json> resendLoginCode() async {
    final client = _authenticating, challenge = loginChallenge;
    if (client == null || challenge == null) throw StateError('请重新登录');
    final result = await client.resendLoginCode(challenge['challenge_id']);
    if (client == _authenticating && identical(challenge, loginChallenge)) {
      loginChallenge = {...challenge, ...result};
      notifyListeners();
    }
    return result;
  }

  Future<void> verifyLoginCode(
    String digits, {
    required bool rememberDevice,
  }) async {
    final client = _authenticating, challenge = loginChallenge;
    if (client == null || challenge == null) throw StateError('请重新登录');
    final result = await client.verifyLogin(
      challenge['challenge_id'],
      digits,
      rememberDevice: rememberDevice,
      deviceName: _pendingName,
    );
    if (client != _authenticating) return;
    await _completeLogin(
      client,
      result,
      _pendingServer,
      _pendingEmail,
      _pendingName,
    );
  }

  Future<void> _completeLogin(
    MobileClient client,
    Json result,
    String endpoint,
    String address,
    String device,
  ) async {
    final trust = result['trust_token'];
    bool trustSaved = true;
    if (trust is String && trust.isNotEmpty) {
      try {
        await remember(
          _trustKey(client, address),
          jsonEncode({'trust_token': trust}),
        );
      } catch (_) {
        // Verification succeeded. An optional trust record must not strand an
        // already consumed challenge or discard the newly issued session.
        trustSaved = false;
      }
    }
    if (_authenticating != client) return;
    _authenticating = null;
    loginChallenge = null;
    _pendingEmail = _pendingName = _pendingServer = '';
    server = endpoint;
    email = address;
    name = device;
    notice = '';
    try {
      await _enter(client);
      if (!trustSaved && api == client) {
        setNotice('已登录；本机未能保存设备信任，下次登录时需要重新验证邮箱');
      }
    } catch (_) {
      setNotice('无法恢复本机登录信息，请重新登录');
      rethrow;
    }
  }

  Future<void> _enter(MobileClient client, {String? restoredNamespace}) async {
    final ns = restoredNamespace ?? _key(client.server, client.accountId!);
    final tokenKey = 'mobile.$ns.tokens', pinKey = 'mobile.$ns.pins';
    api = client;
    _accountNamespace = ns;
    _deviceRegistered = false;
    _androidNameUpdate.pending = null;
    try {
      client.onTokensChanged = (t) {
        if (api != client) return;
        if (t == null || _key(client.server, client.accountId!) != ns) {
          unawaited(_endSession(client, expired: true));
          return;
        }
        unawaited(
          remember(tokenKey, jsonEncode(t)).catchError((Object _) {
            if (api == client) setNotice('登录凭据保存失败');
          }),
        );
      };
      if (restoredNamespace == null) {
        await remember(tokenKey, jsonEncode(client.tokens));
        await remember(
          'mobile.last',
          jsonEncode({
            'ns': ns,
            'server': server,
            'email': email,
            'name': name,
          }),
        );
      } else if (client.accountId != null &&
          _key(client.server, client.accountId!) != ns) {
        await _endSession(client, expired: true);
        return;
      }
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
        if (api != client) return;
        unawaited(
          remember(pinKey, jsonEncode(client.trustedPeers)).catchError((
            Object _,
          ) {
            if (api == client) setNotice('设备信任记录保存失败');
          }),
        );
      };
      incomingMode = savedIncomingMode(await read(scoped('incoming')));
      identity = device;
      await reconnect();
      await _stored;
    } catch (_) {
      if (client == api) {
        identity = null;
        api = null;
        _accountNamespace = null;
        _retry?.cancel();
      }
      client.close();
      rethrow;
    }
  }

  Future<void> resume() =>
      _resuming ??= _resume().whenComplete(() => _resuming = null);

  Future<void> _resume() async {
    final owner = api, connection = socket;
    if (owner == null || identity == null) return;
    if (!online || connection == null) {
      await reconnect();
    } else {
      try {
        await owner.ensureFreshTokens();
        if (api != owner) return;
        await refresh();
        if (socket == connection) {
          try {
            await connection.heartbeat();
          } catch (_) {
            if (socket == connection) {
              _lostSignal(connection);
              unawaited(connection.close().catchError((Object _) {}));
            }
          }
        }
        if (api == owner && !online) await reconnect();
      } catch (e) {
        if (api == owner) setNotice(friendly(e));
      }
    }
    try {
      await _stored;
    } catch (_) {
      if (api == owner) setNotice('登录凭据保存失败');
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
      await owner.ensureFreshTokens();
      if (api != owner) return;
      if (!_deviceRegistered) {
        if (Platform.isAndroid && isGenericAndroidName(name)) {
          final systemName = await readAndroidDeviceName();
          if (api != owner) return;
          if (systemName != null) name = systemName;
        }
        final own = await owner.ensureDevice(
          identity!,
          name: name,
          platform: Platform.isAndroid ? 'android' : 'ios',
        );
        if (api != owner) return;
        if (Platform.isAndroid && own['platform'] == 'android') {
          _androidNameUpdate.stage(own['display_name'] as String?, name);
        }
      }
      final legacyAndroidName = _androidNameUpdate.pending;
      await refresh();
      if (api != owner) return;
      final device = identity!;
      final s = await owner.openSignals(
        device,
        legacyAndroidName: legacyAndroidName,
      );
      if (api != owner) {
        await s.close();
        return;
      }
      _deviceRegistered = true;
      if (legacyAndroidName != null) {
        unawaited(_confirmAndroidLabel(owner, device, legacyAndroidName));
      }
      _retry?.cancel();
      socket = s;
      online = true;
      final live = session;
      if (live != null && live.ready && !live.ended) {
        unawaited(_revalidateLive(owner, live));
      }
      notice = '';
      sub = s.frames.listen(
        (f) {
          unawaited(_frame(f).catchError((Object e) => setNotice(friendly(e))));
        },
        onError: (Object e) {
          if (socket == s) setNotice(friendly(e));
        },
        onDone: () => _lostSignal(s),
      );
    } catch (e) {
      if (api == owner) {
        setNotice(friendly(e));
        _scheduleRetry();
      }
    } finally {
      if (api == owner) {
        connecting = false;
        notifyListeners();
      }
    }
  }

  Future<void> _revalidateLive(MobileClient owner, RtcSession live) async {
    try {
      final current = await owner.getDevice(live.peer);
      final pin = owner.trustedPeers[live.peer];
      if (current['revoked'] != false ||
          pin == null ||
          current['key_version'] != pin['key_version'] ||
          current['public_key'] != pin['public_key']) {
        throw StateError('设备身份已改变');
      }
    } catch (_) {
      if (api == owner && session == live && !live.ended) {
        await live.finish('无法确认会话授权，请重新连接', notifyPeer: false);
      }
    }
  }

  void _lostSignal(SignalConnection connection) {
    if (socket != connection) return;
    _withdraw();
    online = false;
    socket = null;
    final room = session;
    if (room != null &&
        !room.ended &&
        (!room.ready || connection.accessRevoked)) {
      final message = connection.accessRevoked ? '会话授权已撤销' : '信令连接已断开，请重新连接';
      unawaited(room.finish(message, notifyPeer: false));
    }
    notifyListeners();
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _retry?.cancel();
    if (identity != null) _retry = Timer(const Duration(seconds: 8), reconnect);
  }

  Future<void> _confirmAndroidLabel(
    MobileClient owner,
    DeviceIdentity device,
    String attemptedName,
  ) async {
    try {
      final registered = await owner.getDevice(device.id);
      if (api == owner &&
          identical(identity, device) &&
          _androidNameUpdate.confirm(
            attemptedName,
            registered['display_name'] as String?,
          )) {
        await refresh();
      }
    } catch (_) {
      // Display metadata never prevents connection or clears an unconfirmed
      // upgrade. The next regular reconnect can safely try it again.
    }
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
      if (a == api) refreshing = false;
    }
  }

  Future<void> _frame(Json f) async {
    if (f['type'] == 'session.close' && f['sid'] == _pendingSid) {
      _withdraw();
      final room = session;
      if (room?.sid == f['sid'] && room!.awaitingCapture) {
        await room.finish('对方已取消请求', notifyPeer: false);
        return;
      }
    }
    if (f['type'] == 'presence') {
      final p = f['payload'];
      if (p['state'] == 'offline') {
        final peer = p['device_id'];
        if (peer == _pendingPeer) _withdraw();
        if (peer == _outgoingPeer) _outgoingOffline = true;
        await session?.peerOffline(peer);
      }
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
      if (incomingMode == IncomingMode.disabled ||
          session?.ended == false ||
          _inviting) {
        await s.reject(f);
        return;
      }
      _inviting = true;
      _pendingSid = f['sid'];
      _pendingPeer = f['from'];
      final canceled = Completer<void>();
      _cancelApproval = canceled;
      final revision = _policyRevision;
      final deadline = Timer(
        DateTime.parse(f['payload']['expires_at']).difference(DateTime.now()),
        _withdraw,
      );
      try {
        final d = await owner.getDevice(f['from']);
        if (d['revoked'] != false ||
            d['device_id'] != f['from'] ||
            d['key_version'] != f['key_version'] ||
            f['to'] != identity?.id ||
            owner.accountId == null ||
            !await verifySignedFrame(f, d['public_key'])) {
          if (s == socket) await s.reject(f, reason: 'untrusted');
          return;
        }
        final acl = await owner.getAcl(f['to']);
        final entry = (acl['entries'] as List)
            .cast<Json>()
            .where((e) => e['viewer_device_id'] == f['from'])
            .firstOrNull;
        final access = incomingAccess(
          mode: incomingMode,
          sameAccount: d['account_id'] == owner.accountId,
          hasGrant: f['payload']['grant_id'] != null,
          requested: List<String>.from(f['payload']['scopes']),
          aclScopes: entry == null ? null : List<String>.from(entry['scopes']),
        );
        if (s != socket) return;
        if (canceled.isCompleted ||
            access.decision == IncomingDecision.reject ||
            (access.decision == IncomingDecision.ask &&
                !(await approve?.call(
                      d['display_name'],
                      access.scopes,
                      canceled.future,
                    ) ??
                    false)) ||
            revision != _policyRevision) {
          if (s == socket &&
              (!canceled.isCompleted || revision != _policyRevision)) {
            await s.reject(f);
          }
          return;
        }
        if (canceled.isCompleted || s != socket) return;
        await _open(
          f,
          host: true,
          peerName: d['display_name'],
          peerPlatform: d['platform'],
          accepted: access.scopes,
          screenExpected: access.captureScreen,
        );
      } catch (e) {
        if (s == socket && !canceled.isCompleted && session?.sid != f['sid']) {
          try {
            await s.reject(f);
          } catch (_) {}
        }
        rethrow;
      } finally {
        deadline.cancel();
        _withdraw();
        _cancelApproval = null;
        _pendingSid = _pendingPeer = null;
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
  String? _outgoingPeer;
  bool _outgoingOffline = false;
  Future<void> invite(Json peer, {Json? grant}) => _invite(
    peer,
    grant == null
        ? ordinaryViewerScopes(peer['platform'])
        : List<String>.from(grant['scopes'])
              .where(
                const {
                  ...screenScopes,
                  ...fileScopes,
                  ...clipboardScopes,
                  'terminal',
                }.contains,
              )
              .toList(),
    grantId: grant?['grant_id'],
  );

  Future<void> inviteFiles(Json peer) =>
      _invite(peer, const ['view', ...fileScopes], screenExpected: false);
  Future<void> inviteClipboard(Json peer) =>
      _invite(peer, const ['view', ...clipboardScopes], screenExpected: false);

  Future<void> inviteTerminal(Json peer) async {
    // v1 requires view for the RTC handshake. Keyboard, clipboard and file
    // access are separate permissions and are unnecessary for a terminal.
    try {
      await _invite(peer, const ['view', 'terminal'], screenExpected: false);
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
    bool screenExpected = true,
  }) async {
    if (_inviting || session?.ended == false) throw StateError('请先结束当前会话');
    final s = socket;
    if (s == null) throw StateError('正在连接信令服务，请稍后重试');
    _inviting = true;
    _outgoingPeer = peer['device_id'];
    _outgoingOffline = false;
    try {
      final f = await s.invite(
        peer['device_id'],
        formats: viewerFormats,
        scopes: scopes,
        grantId: grantId,
      );
      if (socket != s) return;
      if (_outgoingOffline) throw StateError('对方设备已离线，请重新连接');
      await _open(
        f,
        host: false,
        screenExpected: screenExpected,
        peerName: peer['display_name'],
        peerPlatform: peer['platform'],
      );
    } finally {
      _outgoingPeer = null;
      _inviting = false;
      _early.clear();
    }
  }

  Future<void> _open(
    Json f, {
    required bool host,
    bool screenExpected = true,
    required String peerName,
    required String? peerPlatform,
    List<String>? accepted,
  }) async {
    final room = RtcSession(
      client: api!,
      socket: socket!,
      invite: f,
      host: host,
      screenExpected: screenExpected,
      peerName: peerName,
      peerPlatform: peerPlatform,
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

  Future<List<Json>> trustedLoginDevices() => api!.trustedDevices();

  Future<void> revokeTrustedLoginDevice(Json device) async {
    final owner = api!;
    final key = _trustKey(owner, email);
    await owner.removeTrustedDevice(device['id'] as String);
    if (api == owner && device['current'] == true) await remember(key, null);
  }

  Future<void> logout({bool forgetDevice = false}) async {
    final owner = api;
    if (owner != null) await _endSession(owner, forgetDevice: forgetDevice);
  }

  Future<void> _endSession(
    MobileClient owner, {
    bool expired = false,
    bool forgetDevice = false,
  }) async {
    if (api != owner) return;
    final tokenKey = scoped('tokens'), trustKey = _trustKey(owner, email);
    final room = session, subscription = sub, connection = socket;
    owner.onTokensChanged = null;
    owner.onPinsChanged = null;
    _retry?.cancel();
    _wakeTimer?.cancel();
    _withdraw();
    room?.removeListener(notifyListeners);
    api = null;
    identity = null;
    session = null;
    sub = null;
    socket = null;
    _accountNamespace = null;
    _deviceRegistered = connecting = refreshing = online = false;
    _androidNameUpdate.pending = null;
    incomingMode = IncomingMode.disabled;
    savingIncomingMode = false;
    _policyRevision++;
    _early.clear();
    devices = [];
    code = wake = null;
    notice = expired ? '登录已过期，请重新登录' : '';
    final clearing = Future.wait([
      remember(tokenKey, null),
      if (forgetDevice) remember(trustKey, null),
    ]);
    notifyListeners();
    try {
      await Future.wait<void>([
        clearing.then((_) {}),
        if (room != null) room.finish('已退出账号'),
        if (subscription != null) subscription.cancel(),
        if (connection != null) connection.close(),
        if (!expired) owner.logout(forgetDevice: forgetDevice),
      ]);
    } catch (_) {
      if (api == null && !expired) setNotice('已退出本机，服务端注销尚未确认');
    } finally {
      owner.close();
    }
  }
}
