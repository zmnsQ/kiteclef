import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/main.dart';
import 'package:remote_mobile/session/rtc_session.dart';
import 'package:remote_mobile/shell/account.dart';
import '../widget_test.dart' show LoginFixture;

class _RefusedRoom extends ChangeNotifier implements RtcSession {
  @override
  String get peer => '00000000-0000-4000-8000-000000000002';
  @override
  String get peerName => '剪辑工作站';
  @override
  bool get host => false;
  @override
  bool get ready => false;
  @override
  bool ended = false;
  @override
  String get status => ended ? '对方已拒绝' : '等待对端确认';
  @override
  Never? get browser => null;
  void decline() {
    ended = true;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HostRefuses extends LoginFixture {
  final room = _RefusedRoom();
  @override
  Future<void> inviteTerminal(Json peer) async => opened?.call(room);
}

class _Signaling extends Fake implements SignalConnection {
  _Signaling(this.failure);
  final String failure;
  List<String> requested = [];

  @override
  Future<Json> invite(
    String peer, {
    List<String> scopes = const ['view', 'audio', 'input'],
    List<Json> formats = const [],
    String? grantId,
  }) async {
    requested = scopes;
    throw ProtocolException(failure);
  }
}

void main() {
  const peer = {
    'device_id': 'peer',
    'display_name': '工作站',
    'platform': 'macos',
  };
  testWidgets(
    'the terminal route preserves a host refusal and returns to the same device',
    (tester) async {
      final account = _HostRefuses();
      await account.login(
        endpoint: 'https://test.invalid',
        user: 'fixture@example.test',
        password: 'test',
        deviceName: 'iPhone',
      );
      await tester.pumpWidget(RemoteMobile(account: account));
      await tester.pumpAndSettle();
      await tester.tap(find.text('终端'));
      await tester.pump(const Duration(milliseconds: 500));
      account.room.decline();
      await tester.pumpAndSettle();
      expect(find.text('对方已拒绝'), findsOneWidget);
      await tester.tap(find.text('返回设备'));
      await tester.pumpAndSettle();
      expect(find.text('剪辑工作站'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      account.api?.close();
    },
  );
  test(
    'ordinary desktop control omits terminal; legacy terminal rejection never retries as input',
    () async {
      final legacy = _Signaling('INVALID_MESSAGE');
      final account = Account()..socket = legacy;
      await expectLater(
        account.inviteTerminal(peer),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('尚未支持远程终端'),
          ),
        ),
      );
      expect(legacy.requested, ['view', 'terminal']);
      await expectLater(
        account.invite(peer),
        throwsA(isA<ProtocolException>()),
      );
      expect(legacy.requested, contains('input'));
      expect(legacy.requested, isNot(contains('terminal')));
      await expectLater(
        account.invite(
          peer,
          grant: {
            'grant_id': 'explicit-grant',
            'scopes': ['view', 'terminal', 'seamless'],
          },
        ),
        throwsA(isA<ProtocolException>()),
      );
      expect(legacy.requested, ['view', 'terminal']);
      final denied = _Signaling('FORBIDDEN');
      account.socket = denied;
      await expectLater(
        account.inviteTerminal(peer),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('未授权远程终端'),
          ),
        ),
      );
      expect(denied.requested, ['view', 'terminal']);
    },
  );
}
