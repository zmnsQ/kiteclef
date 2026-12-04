import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';

/// Short-lived assistance data shared by the home and assistance pages.
/// It expires with the authenticated node and is never written to disk.
class AssistanceState extends ChangeNotifier {
  AssistanceState._(this.d) {
    _owner = (d.identity?['device_id'], d.signedIn);
    d.addListener(_onNodeChange);
  }
  static final _sessions = Expando<AssistanceState>();
  static AssistanceState of(DeskController d) =>
      _sessions[d] ??= AssistanceState._(d);
  final DeskController d;
  late (Object?, bool) _owner;
  Iterable<String> get availableScopes => d.signedIn
      ? requestableScopes.where((scope) => scope != 'ports')
      : const ['view', 'audio', 'input'];
  final scopes = <String>{'view', 'audio', 'input'};
  final recent = <({String name, DateTime time, bool incoming})>[];
  String? code;
  DateTime? expiry;
  Future<String>? _issuing;
  Completer<String>? _cancelIssue;
  int _generation = 0;
  String? _lastInvite;
  int get seconds => expiry == null
      ? 0
      : ((expiry!.millisecondsSinceEpoch -
                    DateTime.now().millisecondsSinceEpoch) /
                1000)
            .ceil()
            .clamp(0, 300);
  bool get canIssue => d.allowIncoming && d.signalingOnline;
  bool get live => canIssue && seconds > 0 && code != null;

  void _onNodeChange() {
    final owner = (d.identity?['device_id'], d.signedIn);
    final changedOwner = owner != _owner;
    if (changedOwner) {
      _owner = owner;
      _lastInvite = null;
      recent.clear();
      scopes
        ..clear()
        ..addAll({'view', 'audio', 'input'});
    }
    final invite = d.invite;
    final used =
        invite != null &&
        invite['grant_id'] != null &&
        invite['sid'] != _lastInvite;
    if (changedOwner || !canIssue || used) {
      final hadCode = code != null || _issuing != null;
      _lastInvite = invite?['sid'];
      ++_generation;
      _cancelIssue?.completeError(const RpcFailure('EXPIRED', '协助码请求已失效'));
      _cancelIssue = null;
      _issuing = null;
      code = null;
      expiry = null;
      if (hadCode || changedOwner) notifyListeners();
    }
  }

  Future<String> issue({bool replace = false}) {
    if (d.guestReconnecting) {
      return Future.error(const RpcFailure('OFFLINE', '协助服务正在重连'));
    }
    if (!d.allowIncoming) {
      return Future.error(const RpcFailure('FORBIDDEN', '远程访问已关闭'));
    }
    final pending = _issuing;
    if (pending != null) return pending;
    if (!replace && live) return Future.value(code!);
    return _start(scopes);
  }

  Future<void> updateScopes(Set<String> requested) async {
    final owner = _owner;
    if (d.guestReconnecting) throw const RpcFailure('OFFLINE', '协助服务正在重连');
    if (_issuing case final active?) {
      await active;
    }
    if (_owner != owner) {
      throw const RpcFailure('EXPIRED', '本机身份已更改，请重新选择权限');
    }
    if (!availableScopes.toSet().containsAll(requested)) {
      throw const RpcFailure('FORBIDDEN', '访客仅可共享画面、声音和输入');
    }
    if (setEquals(scopes, requested)) return;
    if (live) {
      await _start(requested);
    } else {
      scopes
        ..clear()
        ..addAll(requested);
      notifyListeners();
    }
  }

  Future<String> _start(Set<String> requested) {
    final generation = _generation;
    final cancel = _cancelIssue = Completer<String>();
    return _issuing =
        Future.any([_newCode(generation, Set.of(requested)), cancel.future])
            .whenComplete(() {
              if (_generation == generation) {
                _issuing = null;
                _cancelIssue = null;
              }
            });
  }

  Future<String> _newCode(int generation, Set<String> requested) async {
    final reply = await d.call('assist.create', {
      'scopes': availableScopes.where(requested.contains).toList(),
    });
    if (_generation != generation || !canIssue) {
      throw const RpcFailure('FORBIDDEN', '远程访问已关闭');
    }
    final value = reply['code'] as String;
    final deadline = DateTime.parse(reply['expires_at']);
    if (!RegExp(r'^\d{8}$').hasMatch(value) ||
        !deadline.isAfter(DateTime.now())) {
      throw const RpcFailure('EXPIRED', '协助码已过期');
    }
    scopes
      ..clear()
      ..addAll(requested);
    code = value;
    expiry = deadline;
    notifyListeners();
    return value;
  }

  Future<void> copy() async {
    final value = await issue();
    if (!live || value != code) throw const RpcFailure('EXPIRED', '协助码已过期');
    await Clipboard.setData(ClipboardData(text: value));
  }

  void record(String name, {required bool incoming}) {
    recent.insert(0, (name: name, time: DateTime.now(), incoming: incoming));
    if (recent.length > 5) recent.removeLast();
    notifyListeners();
  }
}
