import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/main.dart';
import 'package:remote_mobile/session/rtc_session.dart';
import 'widget_test.dart' show LoginFixture;

class _Socket extends Fake implements SignalConnection {}

class _ViewerRoom extends RtcSession {
  _ViewerRoom(MobileClient api, String platform)
    : super(
        client: api,
        socket: _Socket(),
        invite: {'sid': newId(), 'to': 'peer'},
        peerName: '对端设备',
        host: false,
        peerPlatform: platform,
      );
  @override
  final grants = {'view', 'input', 'audio'};

  void update(void Function() change) {
    change();
    notifyListeners();
  }
}

class _Account extends LoginFixture {
  void open(_ViewerRoom room) {
    session = room;
    room.addListener(notifyListeners);
    notifyListeners();
    opened!.call(room);
  }
}

void main() {
  for (final platform in ['android', 'windows']) {
    testWidgets(
      'viewer workbench honors $platform, handshake and live grants',
      (tester) async {
        final account = _Account();
        await account.login(
          endpoint: 'https://test.invalid',
          user: 'fixture',
          password: 'x',
          deviceName: '手机',
        );
        await tester.pumpWidget(RemoteMobile(account: account));
        await tester.pumpAndSettle();
        final room = _ViewerRoom(account.api!, platform)..micNegotiated = true;
        room.deadline.cancel();
        account.open(room);
        await tester.pumpAndSettle();
        expect(find.byTooltip('虚拟键位'), findsNothing);
        expect(find.byTooltip('麦克风'), findsNothing);
        room.update(() => room.ready = true);
        await tester.pumpAndSettle();
        final desktop = platform == 'windows';
        expect(find.byTooltip('虚拟手柄'), findsNothing);
        expect(find.byTooltip('虚拟键位'), findsNothing);
        expect(find.byTooltip('麦克风'), findsNothing);
        await tester.tap(find.byKey(const Key('mobile-open-controls')));
        await tester.pumpAndSettle();
        expect(find.text('虚拟键位'), desktop ? findsOneWidget : findsNothing);
        expect(find.text('麦克风'), desktop ? findsOneWidget : findsNothing);
        room.update(() {
          room.grants.removeAll({'audio', 'input'});
          room.grants.add('file.write');
        });
        await tester.pumpAndSettle();
        expect(find.text('麦克风'), findsNothing);
        expect(find.text('虚拟键位'), findsNothing);
        await tester.ensureVisible(find.text('文件传输'));
        await tester.tap(find.text('文件传输'));
        await tester.pumpAndSettle();
        expect(find.text('对端设备 · 文件传输'), findsOneWidget);
        expect(find.text('发送文件'), findsOneWidget);
        expect(find.text('远端文件'), findsNothing);
        room.update(() => room.grants.remove('file.write'));
        await tester.pumpAndSettle();
        expect(find.text('本次文件共享已结束'), findsOneWidget);
        expect(find.text('发送文件'), findsNothing);
        await tester.pumpWidget(const SizedBox());
        await room.finish('已结束', notifyPeer: false);
        account.api!.close();
      },
    );
  }
}
