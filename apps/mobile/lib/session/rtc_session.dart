import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';
import '../core/native/native_bridge.dart';
import '../workbench/mobile_audio.dart';
import '../terminal/terminal_transport.dart';
import '../core/protocol/wire.dart' show canonicalJson;
import '../core/protocol/mobile_client.dart';
import 'projection_fallback.dart';

const ctrl = 'rd.ctrl.v1', motion = 'rd.motion.v1', files = 'rd.file.v1';
final viewerFormats = [
  for (final dimensions in [
    (1920, 1080),
    (2560, 1440),
    (3840, 2160),
    (320, 180),
    (1280, 720),
  ])
    for (final fps in [
      60,
      30,
      if (dimensions.$1 == 1920) ...[90, 120, 144],
      if (dimensions.$1 == 1280) 8,
    ])
      {
        'width': dimensions.$1,
        'height': dimensions.$2,
        'fps': fps,
        'chroma': '420',
        'codec': 'h264',
        'depth': 8,
        'hdr': false,
      },
];

String fingerprint(String sdp) {
  final matches = RegExp(
    r'^a=fingerprint:sha-256 ([0-9a-fA-F:]+)\r?$',
    multiLine: true,
  ).allMatches(sdp).map((m) => m[1]!.replaceAll(':', '').toLowerCase()).toSet();
  if (matches.length != 1 || matches.single.length != 64) {
    throw const FormatException('媒体证书不匹配');
  }
  return matches.single;
}

/// Session permissions are a subset of the signed acceptance. A complete
/// snapshot travels on the ordered control channel; each actual group transition
/// advances its independent epoch, matching rd-node's Permissions::patch.
class SessionPermissions {
  SessionPermissions(Iterable<String> approved)
    : approved = Set.unmodifiable(approved);
  final Set<String> approved;
  static const groups = ['input', 'clipboard', 'file'];
  final _epochs = {for (final group in groups) group: 0};
  final _off = <String>{};
  Set<String> get effective => Set.unmodifiable(
    approved.where((s) => !_off.contains(s.split('.').first)),
  );
  int epoch(String group) => _epochs[group]!;
  bool allows(String group) =>
      !_off.contains(group) && approved.any((s) => s.split('.').first == group);
  Json get snapshot => {for (final group in groups) group: allows(group)};
  void update(Json snapshot) {
    if (snapshot.length != groups.length ||
        groups.any((g) => snapshot[g] is! bool)) {
      throw const FormatException('权限快照无效');
    }
    for (final g in groups) {
      if (snapshot[g] == true &&
          !approved.any((s) => s.split('.').first == g)) {
        throw const ProtocolException('FORBIDDEN');
      }
      if (snapshot[g] != allows(g) && epoch(g) == 0xffffffff) {
        throw StateError('权限代际已耗尽');
      }
    }
    for (final g in groups) {
      if (snapshot[g] == allows(g)) continue;
      _epochs[g] = epoch(g) + 1;
      if (snapshot[g] == true) {
        _off.remove(g);
      } else {
        _off.add(g);
      }
    }
  }

  bool permitsFrame(String type, int? incomingEpoch, {required bool live}) {
    final group = type.split('.').first;
    if (!groups.contains(group)) return true;
    return allows(group) && (!live || (incomingEpoch ?? 0) == epoch(group));
  }
}

/// Supported peers advertise this marker in the signed session-level SDP.
bool supportsIceRestart(String sdp) =>
    const LineSplitter()
        .convert(sdp)
        .takeWhile((line) => !line.startsWith('m='))
        .where((line) => line == 'a=x-rd-ice-restart:1')
        .length ==
    1;

Json mobileCaptureFormat(Iterable<dynamic> advertised) {
  final formats = advertised
      .whereType<Json>()
      .where(
        (f) =>
            f['codec'] == 'h264' &&
            f['depth'] == 8 &&
            f['chroma'] == '420' &&
            f['hdr'] == false,
      )
      .toList();
  if (formats.isEmpty) throw StateError('对方没有可用 H.264 格式');
  for (final f in formats) {
    if (f['width'] == 1280 && f['height'] == 720 && f['fps'] == 8) return f;
  }
  // Legacy desktops offer only 30/60 Hz formats. The capture source supplies
  // up to eight unique frames a second; prefer the lowest compatible target.
  formats.sort((a, b) {
    final pixelsA = (a['width'] as int) * (a['height'] as int);
    final pixelsB = (b['width'] as int) * (b['height'] as int);
    return pixelsA != pixelsB
        ? pixelsA.compareTo(pixelsB)
        : (a['fps'] as int).compareTo(b['fps'] as int);
  });
  return formats.first;
}

class RtcSession extends ChangeNotifier {
  RtcSession({
    required this.client,
    required this.socket,
    required this.invite,
    required this.host,
    required this.peerName,
    this.peerPlatform,
    this.screenExpected = true,
  }) {
    deadline = Timer(const Duration(seconds: 65), () => fail('会话建立超时'));
  }
  final MobileClient client;
  final SignalConnection socket;
  final Json invite;
  final bool host;
  final String peerName;
  final String? peerPlatform;
  final bool screenExpected;
  int generation = 1;
  bool _peerCanRestart = false;
  String? _acceptHash;
  bool _retrying = false;
  String get sid => invite['sid'];
  String get peer => host ? invite['from'] : invite['to'];
  SessionPermissions? _permissions;
  Set<String> get approvedScopes => _permissions?.approved ?? const {};
  Set<String> get grants => _permissions?.effective ?? const {};
  int permissionEpoch(String group) => _permissions?.epoch(group) ?? 0;
  bool livePermissions = false;
  bool _changingPermissions = false;
  int _peerFileEpoch = 0;
  final _uploads = <String>{}, _downloads = <String>{}, _retired = <String>{};
  final _uploadAccepted = <String>{}, _downloadAccepted = <String>{};
  Completer<void>? _fileAck;
  Future<void> Function()? onFileRevoked;

  String status = '等待对端确认';
  String? clipboard, qualityPreset, _requestedPreset;
  Completer<bool>? _qualityReply;
  int? get targetFps => _format?['fps'] as int?;

  void clearClipboard() {
    clipboard = null;
    notifyListeners();
  }

  Json metrics = {};
  bool _peerTelemetry = false;
  bool _peerProjection = false;
  bool get _offerProjection =>
      Platform.isAndroid && host && screenExpected && grants.contains('view');
  bool get _projectionNegotiated =>
      _offerProjection &&
      _peerProjection &&
      _verified &&
      _readySent &&
      _peerReady;
  bool get _canProject => !ended && ready && _projectionNegotiated;
  late final ProjectionFallback _projection = ProjectionFallback(
    start: () async {
      if (!_canProject) throw StateError('屏幕共享授权已结束');
      await command('projectionStart');
    },
    send: (sequence, frame) async {
      if (!_canProject) throw StateError('屏幕共享授权已结束');
      final jpeg = await NativeBridge.projectionJpeg(frame);
      if (!_canProject || !_projection.sending) return;
      if (jpeg.length > projectionMaxBytes || jpeg.length < 4) {
        throw StateError('共享画面尺寸无效');
      }
      await command('projectionFrame', {
        'seq': sequence,
        'data': base64Encode(jpeg),
      });
    },
    fail: (reason) => unawaited(finish(reason, wireReason: 'unsupported')),
  );
  final _telemetryClock = Stopwatch()..start();
  Duration? _lastTelemetrySent;
  Duration? _lastTelemetryReceived;
  num? _peerEncodeMs;

  bool get _telemetryActive =>
      _verified &&
      _readySent &&
      _peerReady &&
      ready &&
      !ended &&
      grants.contains('view') &&
      _peerTelemetry;

  void _receiveTelemetry(String label, Json frame) {
    if (host ||
        !_telemetryActive ||
        label != ctrl ||
        frame['v'] != 1 ||
        frame['sid'] != sid ||
        frame['ts'] is! int ||
        (frame['ts'] as int) < 0 ||
        (frame.containsKey('generation') &&
            frame['generation'] != generation)) {
      return;
    }
    final data = frame['payload'];
    if (data is! Json) return;
    final value = data['encode_ms'];
    if (value != null && (value is! num || !value.isFinite || value < 0)) {
      return;
    }
    _peerEncodeMs = value as num?;
    _lastTelemetryReceived = _telemetryClock.elapsed;
    metrics = {...metrics, 'encode_ms': _peerEncodeMs};
    notifyListeners();
  }

  Future<void> _sendTelemetry(Json sender) async {
    final now = _telemetryClock.elapsed, last = _lastTelemetrySent;
    if (!host ||
        !_telemetryActive ||
        (last != null && now - last < const Duration(seconds: 1))) {
      return;
    }
    _lastTelemetrySent = now;
    await command('send', {
      'label': ctrl,
      'frame': {
        'v': 1,
        'type': 'media.telemetry',
        'sid': sid,
        'ts': DateTime.now().millisecondsSinceEpoch,
        'payload': {
          for (final key in ['encode_ms', 'fps', 'width', 'height'])
            key: sender[key],
        },
      },
    });
  }

  bool fsAvailable = false, gamepadAvailable = false, micNegotiated = false;
  final _fs = StreamController<Json>.broadcast(),
      _rumble = StreamController<Uint8List>.broadcast();
  bool _peerTerminal = false,
      _terminalRequested = false,
      _terminalFaulted = false;
  bool get _offerTerminal =>
      !host &&
      grants.contains('terminal') &&
      (invite['payload']['scopes'] as List).contains('terminal');
  bool get _terminalAuthorized =>
      _offerTerminal &&
      _peerTerminal &&
      !_terminalFaulted &&
      _verified &&
      _readySent &&
      _peerReady &&
      ready &&
      !ended;
  late final TerminalTransport terminal = TerminalTransport(
    authorized: () => _terminalAuthorized && _terminalRequested,
    inForeground: () =>
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    sendWire: (wire) async {
      if (!_terminalAuthorized || !_terminalRequested) {
        throw StateError('当前会话未授权终端');
      }
      await command('terminalSend', {'wire': wire});
    },
    onProtocolFailure: () {
      _terminalFaulted = true;
      if (!ended) {
        unawaited(
          command('terminalClose').then<void>((_) {}, onError: (Object _) {}),
        );
      }
      notifyListeners();
    },
  );
  bool get terminalAvailable => terminal.available;
  Future<void> _openTerminalChannel() async {
    if (!_terminalAuthorized || _terminalRequested) return;
    _terminalRequested = true;
    try {
      await command('terminalOpen');
    } catch (_) {
      _terminalFaulted = true;
      terminal.setConnected(false);
    }
    if (!ended) notifyListeners();
  }

  Stream<Json> get fsEvents => _fs.stream;
  Stream<Uint8List> get gamepadFeedback => _rumble.stream;
  late final microphoneGate = MobileAudioGate(
    canSend: () =>
        ready && !host && !ended && micNegotiated && grants.contains('audio'),
    setTrack: (enabled) async =>
        await command('microphone', {'enabled': enabled}) == true,
  );
  AppLifecycleListener? _captureLifecycle;
  bool ready = false, ended = false, quality = false;
  bool _hostAcceptSent = false;
  bool firstVideoFrame = false, firstVideoTimedOut = false;
  @protected
  Duration get firstFrameTimeout => const Duration(seconds: 25);

  void _firstVideo() {
    if (ended || !ready || host || firstVideoFrame) return;
    firstVideoFrame = true;
    deadline.cancel();
    status = '已连接';
    notifyListeners();
  }

  bool get waitingForApproval =>
      !ended && !ready && (host ? !_hostAcceptSent : _permissions == null);
  Future<void> peerOffline(String deviceId) async {
    if (peer == deviceId && waitingForApproval) {
      await finish('对方设备已离线，请重新连接', notifyPeer: false);
    }
  }

  bool get awaitingCapture =>
      host && screenExpected && !_hostAcceptSent && !ended;
  bool _channels = false,
      _localDescriptionSent = false,
      _verified = false,
      _peerReady = false,
      _readySent = false,
      _drawing = false;
  String? _answerHash, _remoteFingerprint, _selectId;
  Json? _format, _earlyReady;
  String? _localMid, _localUfrag;
  final _preIce = <Json>[];
  final _seq = <String, int>{}, _rxSeq = <String, int>{};
  final _browserEvents = StreamController<Json>(),
      _signals = StreamController<Json>();
  final _requests = <int, Completer<dynamic>>{};
  final _loaded = Completer<void>();
  int _requestId = 0;
  late Timer deadline;
  Timer? _expires;
  StreamSubscription<Uint8List>? _screen;
  Uint8List? _latestScreen;

  bool _screenDrawn = false;
  Future<void> _drawScreen() async {
    if (!ready || ended || _drawing) return;
    _drawing = true;
    try {
      while (!ended && _latestScreen != null) {
        final frame = _latestScreen!;
        _latestScreen = null;
        await command('draw', {'data': base64Encode(frame)});
        _screenDrawn = true;
      }
    } catch (error) {
      if (!ended) fail(error.toString());
    } finally {
      _drawing = false;
    }
  }

  WebViewController? browser;
  final data = StreamController<Json>.broadcast();
  final binary = StreamController<Uint8List>.broadcast();
  @protected
  void browserEvent(Json event) {
    if (!ended) _browserEvents.add(event);
  }

  @protected
  Future<void> loadBrowser() async {
    final params = Platform.isIOS
        ? WebKitWebViewControllerCreationParams(
            allowsInlineMediaPlayback: true,
            mediaTypesRequiringUserAction: const {},
          )
        : const PlatformWebViewControllerCreationParams();
    final web = WebViewController.fromPlatformCreationParams(
      params,
      onPermissionRequest: microphoneGate.onPermissionRequest,
    );
    browser = web;
    notifyListeners();
    if (web.platform is AndroidWebViewController) {
      await (web.platform as AndroidWebViewController)
          .setMediaPlaybackRequiresUserGesture(false);
    }
    await web.setJavaScriptMode(JavaScriptMode.unrestricted);
    await web.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: (r) =>
            r.url == 'about:blank' || r.url == 'https://mobile.invalid/'
            ? NavigationDecision.navigate
            : NavigationDecision.prevent,
      ),
    );
    await web.addJavaScriptChannel(
      'MobileRTC',
      onMessageReceived: (message) {
        // The terminal wire is nested inside a JSON string. Escaped bytes can
        // occupy twice the length of the already bounded channel message.
        if (ended || message.message.length > 2 * terminalResponseLimit + 128) {
          return;
        }
        final m = jsonDecode(message.message) as Json;
        if (m['type'] == 'reply') {
          final c = _requests.remove(m['id']);
          if (m['error'] != null) {
            c?.completeError(StateError(m['error']));
          } else {
            c?.complete(m['result']);
          }
        } else if (m['type'] == 'loaded') {
          if (!_loaded.isCompleted) _loaded.complete();
        } else {
          browserEvent(m);
        }
      },
    );
    await web.loadHtmlString(
      (await rootBundle.loadString('assets/rtc.html')).replaceFirst(
        '/* MOBILE_AUDIO_LIBRARY */',
        await rootBundle.loadString('assets/mobile_audio.js'),
      ),
      baseUrl: 'https://mobile.invalid/',
    );
    await _loaded.future.timeout(const Duration(seconds: 12));
  }

  Future<void> start({List<String>? accepted}) async {
    if (host && screenExpected) {
      final expiry = DateTime.parse(invite['payload']['expires_at']);
      final remaining =
          expiry.difference(DateTime.now()) - const Duration(seconds: 1);
      final wait = remaining < const Duration(seconds: 45)
          ? remaining
          : const Duration(seconds: 45);
      deadline.cancel();
      deadline = Timer(
        wait,
        () => unawaited(finish('等待系统屏幕共享许可超时', wireReason: 'expired')),
      );
      status = '等待系统屏幕共享许可（仅观看）';
      notifyListeners();
    }
    await loadBrowser();
    if (ended) return;
    if (!host) {
      _captureLifecycle = AppLifecycleListener(
        onHide: () async {
          try {
            await microphoneGate.suspend();
          } catch (_) {
            if (!ended) fail('无法关闭后台麦克风');
          }
          if (!ended) notifyListeners();
        },
      );
    }
    _browserEvents.stream
        .asyncMap(_event)
        .listen((_) {}, onError: (Object e) => fail(e.toString()));
    if (host) {
      _format = mobileCaptureFormat(invite['payload']['formats'] as List);
      if (screenExpected) {
        _screen = NativeBridge.screenFrames.listen(
          (bytes) {
            if (ended) return;
            if (Platform.isAndroid) _projection.capture(bytes);
            if (_projection.sending) return;
            // A static screen can produce just one image before the handshake completes.
            _latestScreen = bytes;
            unawaited(_drawScreen());
          },
          onError: (Object error) {
            if (ended) return;
            if (error is PlatformException && error.code == 'share_ended') {
              unawaited(finish('系统已停止屏幕共享', wireReason: 'revoked'));
            } else {
              fail('屏幕共享已停止');
            }
          },
        );
        try {
          await NativeBridge.startScreenShare();
        } on PlatformException catch (error) {
          final declined =
              error.code == 'share_declined' || error.code == 'share_cancelled';
          await finish(
            declined ? '已取消系统屏幕共享' : '系统屏幕共享不可用',
            wireReason: declined ? 'declined' : 'unsupported',
          );
          return;
        }
      }
      if (ended) {
        return;
      }
      deadline.cancel();
      deadline = Timer(const Duration(seconds: 65), () => fail('会话建立超时'));
      _hostAcceptSent = true;
      final approval = await socket.accept(invite, scopes: accepted!);
      await _accept(approval);
    }
    if (!ended) {
      _signals.stream
          .asyncMap(_signal)
          .listen((_) {}, onError: (Object e) => fail(e.toString()));
    }
  }

  Future<dynamic> command(String method, [Json args = const {}]) async {
    if (ended) throw StateError('会话已结束');
    final id = ++_requestId, c = Completer<dynamic>();
    _requests[id] = c;
    try {
      await browser!.runJavaScript(
        'void window.runCommand($id,${jsonEncode(method)},${jsonEncode(args)})',
      );
      return await c.future.timeout(const Duration(seconds: 12));
    } finally {
      _requests.remove(id);
    }
  }

  void signal(Json frame) {
    if (!ended &&
        frame['sid'] == sid &&
        frame['from'] == peer &&
        frame['generation'] is int &&
        frame['generation'] >= generation &&
        frame['generation'] <= generation + 1) {
      _signals.add(frame);
    }
  }

  Future<void> _accept(Json frame) async {
    _permissions = SessionPermissions(
      (frame['payload']['granted'] as List).cast<String>(),
    );
    _expires = Timer(
      DateTime.parse(frame['payload']['expires_at']).difference(DateTime.now()),
      () => fail('授权已到期'),
    );
    _acceptHash = await frameHash(frame);
    final servers = await initialIceServers(client, socket, sid);
    if (ended) return;
    await command('init', {
      'host': host,
      'audio': grants.contains('audio'),
      'files': grants.any((g) => g.startsWith('file.')),
      'input': grants.contains('input'),
      'terminal': _offerTerminal,
      'iceServers': servers,
      'width': _format?['width'],
      'height': _format?['height'],
    });
    status = '正在建立加密连接';
    notifyListeners();
    if (!host) await _local(false, await frameHash(frame));
  }

  Future<void> _local(bool answer, String parentHash) async {
    final sdp =
        await command('local', {
              'host': answer,
              'restart': generation > 1,
              'generation': generation,
              'input': grants.contains('input'),
            })
            as String;
    _localMid = RegExp(
      r'^a=mid:([^\r\n]+)',
      multiLine: true,
    ).firstMatch(sdp)?[1];
    _localUfrag = RegExp(
      r'^a=ice-ufrag:([^\r\n]+)',
      multiLine: true,
    ).firstMatch(sdp)?[1];
    final f = await socket
        .sendSigned(answer ? 'rtc.answer' : 'rtc.offer', peer, sid, {
          answer ? 'offer_hash' : 'accept_hash': parentHash,
          'sdp': sdp,
          'fingerprint_sha256': fingerprint(sdp),
        }, generation: generation);
    if (answer) _answerHash = await frameHash(f);
    _localDescriptionSent = true;
    await _flushIce();
    await _verify();
  }

  Future<void> _signal(Json f) async {
    if (ended) return;
    final incomingGen = f['generation'] as int;
    if (incomingGen != generation) {
      if (!host ||
          f['type'] != 'rtc.offer' ||
          incomingGen != generation + 1 ||
          !_peerCanRestart ||
          ready ||
          _verified) {
        return;
      }
      generation = incomingGen;
      _resetIce();
    }
    final p = f['payload'] as Json;
    switch (f['type']) {
      case 'session.accept':
        await _accept(f);
      case 'session.reject':
        await finish(switch (p['reason']) {
          'expired' => '对端未在有效期内确认',
          'unsupported' =>
            screenExpected
                ? '对端无法提供本次屏幕共享'
                : (invite['payload']['scopes'] as List).contains('terminal')
                ? '此版本不支持直接打开远程终端，请使用支持独立终端的桌面客户端'
                : '对端暂不支持此次工具连接',
          'untrusted' => '对端未能验证设备身份',
          _ => '对方已拒绝',
        }, notifyPeer: false);
      case 'session.close':
        await finish(switch (p['reason']) {
          'expired' => '对端会话已超时',
          'unsupported' => '对端无法提供本次屏幕共享',
          'transport' => '对端媒体连接已中断',
          'revoked' => '对端已撤销授权',
          'identity' => '对端未能验证设备身份',
          _ => '对端已结束会话',
        }, notifyPeer: false);
      case 'rtc.offer':
      case 'rtc.answer':
        final offer = f['type'] == 'rtc.offer';
        if (host != offer || fingerprint(p['sdp']) != p['fingerprint_sha256']) {
          throw StateError('证书验证失败');
        }
        _peerCanRestart = supportsIceRestart(p['sdp']);
        _remoteFingerprint = p['fingerprint_sha256'];
        await command('remote', {
          'type': offer ? 'offer' : 'answer',
          'sdp': p['sdp'],
        });
        if (offer) {
          await _local(true, await frameHash(f));
        } else {
          _answerHash = await frameHash(f);
          await _verify();
        }
      case 'ice.candidate':
        await command('add', p);
      case 'ice.end':
        await command('add');
      case 'rtc.restart_request':
        if (!ready && !host && _peerCanRestart) await _retryIce();
    }
  }

  void _resetIce() {
    metrics = {};
    _peerTelemetry = false;
    _peerEncodeMs = null;
    _lastTelemetrySent = null;
    _lastTelemetryReceived = null;
    _peerTerminal = false;
    _terminalRequested = false;
    _terminalFaulted = false;
    terminal.setConnected(false);
    _localDescriptionSent = false;
    _preIce.clear();
    _answerHash = null;
    _remoteFingerprint = null;
    _channels = false;
    _peerReady = false;
    _earlyReady = null;
    _readySent = false;
    _verifying = false;
    _verified = false;
    _selectId = null;
    _seq.clear();
    _rxSeq.clear();
  }

  /// Supply direct candidates and optional TURN in generation one. A legacy
  /// rd-node never accepts an ICE restart; ICE itself prefers direct pairs.
  static Future<List<Json>> initialIceServers(
    MobileClient client,
    SignalConnection socket,
    String sid,
  ) async {
    final replies = await Future.wait([
      client.instance(),
      socket
          .requestRelay(sid, generation: 1, reason: 'refresh')
          .timeout(const Duration(seconds: 3))
          .then<Json?>((value) => value)
          .onError<ProtocolException>((error, stack) {
            if (!const {
              'RELAY_UNAVAILABLE',
              'CAPABILITY_UNAVAILABLE',
              'RATE_LIMITED',
              'FORBIDDEN',
              'UNAVAILABLE',
            }.contains(error.code)) {
              Error.throwWithStackTrace(error, stack);
            }
            return null;
          })
          .onError<TimeoutException>((_, _) => null),
    ]);
    final stun = List<String>.from(replies.first!['stun_urls']);
    final ticket = replies.last?['payload'] as Json?;
    return [
      if (stun.isNotEmpty) {'urls': stun},
      if (ticket != null)
        {
          'urls': ticket['urls'],
          'username': ticket['username'],
          'credential': ticket['credential'],
        },
    ];
  }

  Future<void> _retryIce() async {
    if (ended ||
        !_peerCanRestart ||
        ready ||
        _channels ||
        _verified ||
        _retrying ||
        host ||
        generation != 1 ||
        _acceptHash == null ||
        _answerHash == null) {
      return;
    }
    _retrying = true;
    generation++;
    _resetIce();
    status = '正在重新建立连接';
    notifyListeners();
    await _local(false, _acceptHash!);
  }

  Future<void> _event(Json m) async {
    if (ended) return;
    switch (m['type']) {
      case 'ice':
        if (m['generation'] != null && m['generation'] != generation) return;
        _preIce.add(m);
        await _flushIce();
      case 'channels':
        _channels = true;
        await _verify();
      case 'iceFailed':
        if (_peerCanRestart &&
            !ready &&
            generation == 1 &&
            !_channels &&
            !_verified) {
          if (!host) await _retryIce();
        } else {
          await finish('媒体连接已中断', wireReason: 'transport');
        }
      case 'disconnected':
        await finish('连接已中断', wireReason: 'transport');
      case 'projectionReply':
        if (_canProject && m['text'] is String) _projection.reply(m['text']);
      case 'terminal':
        if (terminalAvailable && m['wire'] is String) {
          terminal.receive(m['wire']);
        }
      case 'fs':
        if (ready && fsAvailable && m['frame'] is Json) _fs.add(m['frame']);
      case 'rumble':
        if (ready && gamepadAvailable) _rumble.add(base64Decode(m['data']));
      case 'microphoneOff':
        microphoneGate.didStop();
        notifyListeners();
      case 'extension':
        if (m['label'] == projectionChannel) {
          if (_projectionNegotiated) _projection.channel(m['open'] == true);
          return;
        }
        if (m['label'] == terminalChannel) {
          if (m['open'] == false && _terminalRequested) _terminalFaulted = true;
          terminal.setConnected(
            m['open'] == true &&
                m['ordered'] == true &&
                m['reliable'] == true &&
                _terminalAuthorized &&
                _terminalRequested,
          );
        }
        if (m['label'] == 'rd.fs.v1') {
          fsAvailable =
              m['open'] == true &&
              permissionEpoch('file') == 0 &&
              grants.any((g) => g.startsWith('file.'));
        }
        if (m['label'] == 'rd.gamepad.v1') {
          gamepadAvailable =
              !host &&
              m['open'] == true &&
              permissionEpoch('input') == 0 &&
              grants.contains('input');
        }
        notifyListeners();
      case 'playbackBlocked':
        status = '系统暂停了媒体播放';
        notifyListeners();
      case 'videoPresented':
        if (m['generation'] == generation) _firstVideo();
      case 'stats':
        if (!ready || m['generation'] != generation) return;
        if (m['videoDecoded'] == true) _firstVideo();
        if (_offerProjection && _screenDrawn && m['videoSent'] is bool) {
          _projection.sample(sent: m['videoSent']);
        }
        final old = metrics['path'];
        final last = _lastTelemetryReceived;
        metrics = {
          ...m,
          'encode_ms':
              _telemetryActive &&
                  last != null &&
                  _telemetryClock.elapsed - last <= const Duration(seconds: 3)
              ? _peerEncodeMs
              : null,
        };
        notifyListeners();
        final path = m['path'];
        if (path is String && path != old) {
          unawaited(
            client
                .reportPath(
                  sid,
                  socket.identity.id,
                  generation,
                  path.toUpperCase(),
                )
                .then<void>((_) {}, onError: (Object _) {}),
          );
        }
        if (m['sender'] is Json) await _sendTelemetry(m['sender'] as Json);
      case 'message':
        await _message(m['label'], m['frame']);
      case 'chunk':
        if (ready && grants.contains(host ? 'file.write' : 'file.read')) {
          final bytes = base64Decode(m['data']);
          final chunk = FileChunk.decode(bytes);
          if (chunk.sessionId == sid &&
              chunk.generation == generation &&
              _downloadAccepted.contains(chunk.fileId)) {
            binary.add(bytes);
          }
        }
    }
  }

  Future<void> _flushIce() async {
    if (!_localDescriptionSent) return;
    while (_preIce.isNotEmpty) {
      final event = _preIce.removeAt(0);
      final candidate = event['candidate'] as Json?;
      final ufrag = candidate?['usernameFragment'] ?? event['ufrag'];
      if (ufrag != null && ufrag != _localUfrag) continue;
      if (candidate != null &&
          (candidate['sdpMid'] != _localMid || candidate['candidate'] == '')) {
        continue;
      }
      await socket.sendSigned(
        candidate == null ? 'ice.end' : 'ice.candidate',
        peer,
        sid,
        {
          'mid': _localMid,
          'ufrag': _localUfrag,
          if (candidate != null) 'candidate': candidate['candidate'],
        },
        generation: generation,
      );
    }
  }

  bool _verifying = false;
  Future<void> _verify() async {
    if (!_channels ||
        _answerHash == null ||
        _remoteFingerprint == null ||
        _verifying ||
        _verified) {
      return;
    }
    _verifying = true;
    await command('verify', {'fingerprint': _remoteFingerprint});
    _verified = true;
    final early = _earlyReady;
    if (early != null) {
      _checkReady(early);
      _earlyReady = null;
    }
    await _wire('session.ready', {
      'answer_hash': _answerHash,
      'profile_requests': false,
      'live_permissions': true,
      'extensions': [
        if (_offerProjection) projectionChannel,
        if (_offerTerminal) terminalChannel,
        if (grants.contains('view')) 'media.telemetry',
      ],
    });
    _readySent = true;
    await _maybeSelect();
    await _openTerminalChannel();
  }

  void _checkReady(Json body) {
    if (body['answer_hash'] != _answerHash) throw StateError('会话摘要验证失败');
    if (_peerReady) throw StateError('会话重复确认');
    _peerReady = true;
    _peerTerminal =
        (body['extensions'] as List?)?.contains(terminalChannel) == true;
    _peerTelemetry =
        (body['extensions'] as List?)?.contains('media.telemetry') == true;
    _peerProjection =
        (body['extensions'] as List?)?.contains(projectionChannel) == true;
    livePermissions = body['live_permissions'] == true;
    quality = body['profile_requests'] == true;
  }

  Future<void> _maybeSelect() async {
    if (host && _peerReady && _readySent && _selectId == null) {
      _selectId = newId();
      if (_projectionNegotiated) await command('projectionArm');
      await _wire('media.select', {'format': _format}, id: _selectId);
    }
  }

  Future<void> _message(String label, Json f) async {
    // Negotiated telemetry has its own short envelope on the control channel.
    if (f['type'] == 'media.telemetry') {
      _receiveTelemetry(label, f);
      return;
    }
    validateChannelFrame(f);
    final t = f['type'] as String;
    if (f['v'] != 1 ||
        f['generation'] != generation ||
        f['sid'] != sid ||
        !validDeviceId(f['id']) ||
        _label(t) != label ||
        f['seq'] is! int ||
        f['seq'] <= (_rxSeq[label] ?? 0)) {
      return;
    }
    _rxSeq[label] = f['seq'];
    final p = f['payload'] as Json;
    if (t == 'session.ready') {
      // Remote DTLS and the WSS answer can arrive on different queues.
      if (_answerHash == null) {
        _earlyReady = p;
        return;
      }
      _checkReady(p);
      await _verify();
      await _maybeSelect();
      return;
    }
    if (!_verified || !_peerReady) throw StateError('对端媒体握手未完成');
    if (t == 'session.permissions' || t == 'session.permissions.ack') {
      if (!ready || !livePermissions) throw StateError('会话未协商实时权限');
      if (t == 'session.permissions' && !host) {
        await _applyPermissions(p);
        if (!ended) {
          await _wire('session.permissions.ack', {
            'file_epoch': permissionEpoch('file'),
          });
        }
      } else if (t == 'session.permissions.ack' && host) {
        final epoch = p['file_epoch'] as int;
        if (epoch > permissionEpoch('file')) throw StateError('文件权限确认超出当前代际');
        if (epoch > _peerFileEpoch) _peerFileEpoch = epoch;
        if (epoch == permissionEpoch('file') &&
            !(_fileAck?.isCompleted ?? true)) {
          _fileAck!.complete();
        }
      } else {
        throw StateError('权限消息方向无效');
      }
      return;
    }
    if (!_permissions!.permitsFrame(
      t,
      f['permission_epoch'] as int?,
      live: livePermissions,
    )) {
      return;
    }
    if (t.startsWith('file.') &&
        (!ready || !_fileAllowed(t, false) || !_trackFile(t, p, false))) {
      return;
    }
    if (t == 'media.select' &&
        !host &&
        (invite['payload']['formats'] as List).any(
          (f) => canonicalJson(f) == canonicalJson(p['format']),
        )) {
      _format = p['format'];
      await _wire('media.confirm', {'select_id': f['id']});
      await _active();
    } else if (t == 'media.confirm' && host && p['select_id'] == _selectId) {
      await _active();
    } else if (ready) {
      if (t == 'clipboard.text' &&
          grants.contains(host ? 'clipboard.write' : 'clipboard.read')) {
        clipboard = p['text'];
        notifyListeners();
      }
      if (t == 'media.profile.result' &&
          !host &&
          p['preset'] == _requestedPreset) {
        if (p['applied'] == true) qualityPreset = p['preset'];
        if (_qualityReply?.isCompleted == false) {
          _qualityReply?.complete(p['applied'] == true);
        }
        notifyListeners();
      }
      if (t == 'clipboard.text' &&
          !grants.contains(host ? 'clipboard.write' : 'clipboard.read')) {
        return;
      }
      if (t.startsWith('input.') && !host) return;
      data.add(f);
    }
  }

  Future<void> _active() async {
    if (ready || ended) return;
    final current = await client.getDevice(peer),
        pin = client.trustedPeers[peer];
    if (current['revoked'] != false ||
        current['public_key'] != pin?['public_key'] ||
        current['key_version'] != pin?['key_version']) {
      throw StateError('设备身份已改变');
    }
    if (ended) return;
    final negotiated = await command('play');
    if (ended) return;
    micNegotiated = negotiated is Map && negotiated['microphone'] == true;
    deadline.cancel();
    ready = true;
    if (_offerProjection) {
      _projection.activate(negotiated: _projectionNegotiated);
    }
    if (host && screenExpected) unawaited(_drawScreen());
    if (host && screenExpected) {
      status = '正在共享屏幕 · 对端仅可观看';
    } else if (screenExpected) {
      status = '等待对端首帧';
      deadline = Timer(firstFrameTimeout, () {
        if (firstVideoFrame || ended) return;
        firstVideoTimedOut = true;
        unawaited(finish('未收到可解码的画面，请重新连接', wireReason: 'transport'));
      });
    } else {
      status = '工具通道已连接';
    }
    notifyListeners();
    await _openTerminalChannel();
  }

  static String _label(String type) => type.startsWith('file.')
      ? files
      : type == 'input.motion'
      ? motion
      : ctrl;
  Future<String> _wire(String t, Json p, {String? id}) async {
    id ??= newId();
    final label = _label(t), seq = (_seq[label] ?? 0) + 1;
    _seq[label] = seq;
    final frame = {
      'v': 1,
      'sid': sid,
      'generation': generation,
      'id': id,
      'seq': seq,
      'type': t,
      if (livePermissions &&
          SessionPermissions.groups.contains(t.split('.').first))
        'permission_epoch': permissionEpoch(t.split('.').first),
      'payload': p,
    };
    validateChannelFrame(frame);
    await command('send', {'label': label, 'frame': frame});
    return id;
  }

  Future<void> send(String type, Json payload) async {
    if (!ready || ended) throw StateError('需要活动会话');
    final permitted =
        (!host && grants.contains('input') && type.startsWith('input.')) ||
        (!host && quality && type == 'media.profile.request') ||
        (type == 'clipboard.text' &&
            grants.contains(host ? 'clipboard.read' : 'clipboard.write')) ||
        (type.startsWith('file.') && _fileAllowed(type, true));
    if (!permitted) throw StateError('对端未授予此权限');
    if (type.startsWith('file.')) {
      if (type == 'file.offer' &&
          host &&
          livePermissions &&
          _peerFileEpoch != permissionEpoch('file')) {
        final epoch = permissionEpoch('file');
        await (_fileAck ??= Completer<void>()).future.timeout(
          const Duration(seconds: 3),
        );
        if (ended ||
            epoch != permissionEpoch('file') ||
            _peerFileEpoch != epoch ||
            !_fileAllowed(type, true)) {
          throw StateError('文件权限已改变');
        }
      }
      if (!_trackFile(type, payload, true)) throw StateError('文件任务已失效');
    }
    await _wire(type, payload);
  }

  bool _fileAllowed(String type, bool outgoing) {
    final sender = type == 'file.offer' || type == 'file.commit'
        ? outgoing
        : !outgoing;
    return grants.contains(host == sender ? 'file.read' : 'file.write');
  }

  // A chunk carries no permission epoch. Bind it to the exact direction and
  // accepted transfer ID, and never reuse an ID canceled by a permission change.
  bool _trackFile(String t, Json p, bool outgoing) {
    final id = p['file_id'] as String;
    if (_retired.contains(id)) return false;
    final offerByUs = t == 'file.offer' || t == 'file.commit'
        ? outgoing
        : !outgoing;
    final offers = offerByUs ? _uploads : _downloads;
    final accepted = offerByUs ? _uploadAccepted : _downloadAccepted;
    if (t == 'file.offer') {
      offers.add(id);
      return true;
    }
    if (!offers.contains(id)) return false;
    if (t == 'file.accept') accepted.add(id);
    if (t == 'file.result') {
      offers.remove(id);
      accepted.remove(id);
    }
    return true;
  }

  Future<void> _applyPermissions(Json flags) async {
    final p = _permissions!;
    final fileWasOn = p.allows('file'), clipboardWasOn = p.allows('clipboard');
    p.update(flags);
    if (clipboardWasOn && !p.allows('clipboard')) clipboard = null;
    if (!p.allows('input')) gamepadAvailable = false;
    if (fileWasOn && !p.allows('file')) {
      final needsDrain =
          fsAvailable || _uploads.isNotEmpty || _downloads.isNotEmpty;
      fsAvailable = false;
      _retired.addAll([..._uploads, ..._downloads]);
      _uploads.clear();
      _downloads.clear();
      _uploadAccepted.clear();
      _downloadAccepted.clear();
      final ack = _fileAck;
      _fileAck = null;
      if (ack != null && !ack.isCompleted) ack.complete();
      notifyListeners();
      final drain = onFileRevoked;
      if (drain != null) {
        try {
          await drain();
        } catch (_) {
          await finish('无法安全撤回文件权限');
          rethrow;
        }
      } else if (needsDrain) {
        await finish('文件权限已撤回，已结束当前传输会话');
      }
    } else {
      notifyListeners();
    }
  }

  Future<void> setHostPermissions({
    bool? input,
    bool? clipboard,
    bool? file,
  }) async {
    if (!host || ended || !ready || _changingPermissions) {
      throw StateError('当前无法调整权限');
    }
    _changingPermissions = true;
    try {
      final previous = _permissions!.snapshot;
      final flags = {
        ...previous,
        'input': ?input,
        'clipboard': ?clipboard,
        'file': ?file,
      };
      if (canonicalJson(flags) == canonicalJson(previous)) return;
      await _applyPermissions(flags);
      if (ended) return;
      if (!livePermissions) {
        await finish('权限已改变，请重新连接');
        return;
      }
      try {
        await _wire('session.permissions', flags);
      } catch (_) {
        await finish('权限同步中断');
        rethrow;
      }
    } finally {
      _changingPermissions = false;
    }
  }

  Future<void> control(String type, Json payload) async {
    if (type == 'microphone.set') {
      await microphoneGate.setEnabled(payload['enabled'] == true);
      notifyListeners();
      return;
    }
    if (type == 'media.profile.request') {
      if (_qualityReply != null) throw StateError('正在切换画质');
      final reply = Completer<bool>();
      _qualityReply = reply;
      _requestedPreset = payload['preset'];
      try {
        await send(type, payload);
        if (!await reply.future.timeout(const Duration(seconds: 10))) {
          throw StateError('对端未应用此画质');
        }
      } finally {
        _qualityReply = null;
        _requestedPreset = null;
      }
      return;
    }
    await send(type, payload);
  }

  Future<void> sendFs(Json message) async {
    if (!ready ||
        ended ||
        !fsAvailable ||
        utf8.encode(jsonEncode(message)).length > 64000) {
      throw StateError('对端未开放文件浏览');
    }
    await command('send', {'label': 'rd.fs.v1', 'frame': message});
  }

  Future<void> sendGamepad(Uint8List packet) async {
    if (!ready ||
        ended ||
        host ||
        !gamepadAvailable ||
        !grants.contains('input') ||
        packet.length > 23) {
      throw StateError('手柄通道未连接');
    }
    await command('send', {
      'label': 'rd.gamepad.v1',
      'bytes': base64Encode(packet),
    });
  }

  Future<void> sendChunk(Uint8List bytes) async {
    if (!ready || !grants.contains(host ? 'file.read' : 'file.write')) {
      throw StateError('未授权文件发送');
    }
    final chunk = FileChunk.decode(bytes);
    if (chunk.sessionId != sid ||
        chunk.generation != generation ||
        !_uploadAccepted.contains(chunk.fileId)) {
      throw StateError('文件授权已失效');
    }
    await command('send', {'label': files, 'bytes': base64Encode(bytes)});
  }

  void fail(String reason) {
    if (!ended) {
      final unsupported =
          awaitingCapture ||
          reason.contains('H.264') ||
          reason.contains('编码') ||
          reason.contains('共享');
      unawaited(
        finish(reason, wireReason: unsupported ? 'unsupported' : 'transport'),
      );
    }
  }

  Future<void> finish(
    String reason, {
    bool notifyPeer = true,
    String wireReason = 'user',
  }) async {
    if (ended) return;
    _captureLifecycle?.dispose();
    microphoneGate.close();
    ended = true;
    _projection.close();
    _latestScreen = null;
    ready = false;
    metrics = {};
    _telemetryClock.stop();
    terminal.dispose();
    status = reason;
    deadline.cancel();
    _expires?.cancel();
    if (!(_fileAck?.isCompleted ?? true)) _fileAck!.complete();
    notifyListeners();
    if (notifyPeer) {
      final notify = host && !_hostAcceptSent
          ? socket.reject(
              invite,
              reason: wireReason == 'user' ? 'declined' : wireReason,
            )
          : socket.closeSession(
              sid,
              peer,
              generation: generation,
              reason: wireReason,
            );
      unawaited(notify.then<void>((_) {}, onError: (Object _) {}));
    }
    if (host && screenExpected) {
      try {
        await NativeBridge.stopScreenShare();
      } catch (_) {}
    }
    await _screen?.cancel();
    try {
      await browser?.runJavaScript("void window.runCommand(-1,'close',{})");
    } catch (_) {}
    for (final c in _requests.values) {
      if (!c.isCompleted) c.completeError(StateError('会话已结束'));
    }
    unawaited(_signals.close());
    unawaited(_browserEvents.close());
    await data.close();
    await binary.close();
    await _fs.close();
    await _rumble.close();
  }
}
