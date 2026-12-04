import 'dart:async';
import 'dart:typed_data';

const projectionChannel = 'rd.projection.jpeg.v1';
const projectionMaxBytes = 49152;

enum _Phase { waiting, probing, offered, sending, rtp, closed }

/// One stream per authenticated session. The OS capture remains its only source.
class ProjectionFallback {
  ProjectionFallback({
    required this.start,
    required this.send,
    required this.fail,
  });
  final Future<void> Function() start;
  final Future<void> Function(int, Uint8List) send;
  final void Function(String) fail;
  _Phase _phase = _Phase.waiting;
  bool _negotiated = false, _channelOpen = false, _probeElapsed = false;
  Timer? _deadline, _probe, _pace;
  Uint8List? _latest;
  int _sequence = 0;
  int? _outstanding;
  bool _writing = false;
  int _zeroSamples = 0;
  bool get sending => _phase == _Phase.sending;

  void activate({required bool negotiated}) {
    if (_phase != _Phase.waiting) return;
    _negotiated = negotiated;
    _phase = _Phase.probing;
    _probe = Timer(const Duration(seconds: 5), () {
      _probeElapsed = true;
      _offer();
    });
    _timeout('当前设备无法发送 H.264，未建立兼容画面通道');
  }

  void sample({required bool sent}) {
    if (_phase != _Phase.probing) return;
    if (sent) {
      _preferRtp();
    } else {
      _zeroSamples++;
      _offer();
    }
  }

  void _preferRtp() {
    _phase = _Phase.rtp;
    _probe?.cancel();
    _deadline?.cancel();
    _latest = null;
  }

  void channel(bool open) {
    _channelOpen = open;
    if (!open && (_phase == _Phase.offered || sending)) {
      _stop('兼容画面通道已断开');
    } else if (open) {
      _offer();
    }
  }

  void capture(Uint8List jpeg) {
    if (_phase == _Phase.rtp || _phase == _Phase.closed) return;
    _latest = jpeg;
    _offer();
    _pump();
  }

  void _offer() {
    if (_phase != _Phase.probing ||
        !_probeElapsed ||
        _zeroSamples < 2 ||
        !_negotiated ||
        !_channelOpen ||
        _latest == null) {
      return;
    }
    _phase = _Phase.offered;
    _timeout('对端未确认兼容画面通道');
    unawaited(start().catchError((Object _) => _stop('兼容画面通道不可用')));
  }

  void reply(String message) {
    if (_phase == _Phase.closed) return;
    if (_phase == _Phase.offered && message == 'rtp-active') {
      _preferRtp();
    } else if (_phase == _Phase.offered && message == 'ok') {
      _deadline?.cancel();
      _phase = _Phase.sending;
      _pump();
    } else if (sending &&
        _outstanding != null &&
        message == 'ack:$_outstanding') {
      _deadline?.cancel();
      _outstanding = null;
      _pump();
    } else {
      _stop('兼容画面通道确认无效');
    }
  }

  void _pump() {
    final frame = _latest;
    if (!sending ||
        frame == null ||
        _writing ||
        _outstanding != null ||
        _pace != null) {
      return;
    }
    _latest = null;
    if (_sequence == 0xffffffff) {
      _stop('兼容画面序列已结束');
      return;
    }
    final sequence = ++_sequence;
    _outstanding = sequence;
    // Start pacing after the actual send, including compression time. An ACK can
    // arrive before the platform call returns.
    _writing = true;
    _timeout('对端未确认共享画面');
    unawaited(
      send(sequence, frame).then<void>((_) {
        _writing = false;
        if (!sending) return;
        _pace = Timer(const Duration(milliseconds: 250), () {
          _pace = null;
          _pump();
        });
      }, onError: (Object _) => _stop('无法发送系统共享画面')),
    );
  }

  void _timeout(String reason) {
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 10), () => _stop(reason));
  }

  void _stop(String reason) {
    if (_phase == _Phase.closed) return;
    close();
    fail(reason);
  }

  void close() {
    _phase = _Phase.closed;
    _latest = null;
    _probe?.cancel();
    _pace?.cancel();
    _deadline?.cancel();
  }
}
