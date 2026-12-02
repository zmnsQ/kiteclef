import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/session/rtc_session.dart';
import 'package:remote_mobile/shell/session_permissions.dart';

class _SharedRoom extends ChangeNotifier implements RtcSession {
  @override
  final approvedScopes = {'view', 'file.read'};
  @override
  final grants = {'view', 'file.read'};
  @override
  bool livePermissions = true;
  @override
  bool ended = false;
  @override
  String get peerName => '测试工作站';

  void useLegacyPeer() {
    livePermissions = false;
    notifyListeners();
  }

  @override
  Future<void> setHostPermissions({
    bool? input,
    bool? clipboard,
    bool? file,
  }) async {
    if (file == false) grants.remove('file.read');
    if (file == true) grants.add('file.read');
    if (!livePermissions) ended = true;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'sharing controls expose approved permissions and explain legacy disconnects',
    (tester) async {
      final room = _SharedRoom();
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SessionPermissionSheet(room))),
      );
      expect(find.text('文件传输'), findsOneWidget);
      expect(find.text('剪贴板'), findsNothing);
      expect(find.text('键鼠与手柄'), findsNothing);
      await tester.tap(find.text('文件传输'));
      await tester.pumpAndSettle();
      expect(room.grants, {'view'});
      await tester.tap(find.text('文件传输'));
      await tester.pumpAndSettle();
      expect(room.grants, {'view', 'file.read'});
      room.useLegacyPeer();
      await tester.pump();
      expect(find.textContaining('立即结束'), findsOneWidget);
      await tester.tap(find.text('文件传输'));
      await tester.pumpAndSettle();
      expect(find.text('共享已结束'), findsOneWidget);
    },
  );
}
