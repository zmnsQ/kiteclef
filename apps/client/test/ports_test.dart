import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/ports.dart';

class _Ports extends DeskController {
  final calls = <(String, Obj)>[];
  final rules = <Obj>[];
  @override
  Future<Obj> active(String m, [Obj p = const {}]) async {
    calls.add((m, p));
    if (m == 'ports.create') {
      rules.add({
        'name': p['name'],
        'direction': p['direction'],
        'local_port': p['local_port'],
        'rule_id': '1234',
        'state': 'awaiting_peer',
        'local_role': 'listen',
        'created_here': true,
      });
    } else if (m == 'ports.approve') {
      rules.first.addAll({'state': 'active', 'local_port': p['local_port']});
    } else if (m == 'ports.stop') {
      rules.first['state'] = 'stopped';
    } else if (m == 'ports.remove') {
      rules.clear();
    }
    return {'rules': List<Obj>.of(rules)};
  }
}

void main() {
  testWidgets(
    'requires an active session and sends only the explicitly chosen local port',
    (t) async {
      final d = _Ports();
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: PortsPage(d)),
        ),
      );
      expect(find.text('连接设备后管理端口'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '新建映射'))
            .onPressed,
        isNull,
      );
      d.sid = 'session-a';
      d.ready = true;
      d.sessionExtensions = {'ports'};
      d.changed();
      await t.pumpAndSettle();
      await t.tap(find.text('新建映射'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, '规则名称'), '开发服务');
      await t.enterText(find.widgetWithText(TextField, '本机监听端口'), '65536');
      await t.tap(find.text('发送申请'));
      await t.pump();
      expect(find.text('端口应在 1 到 65535 之间'), findsOneWidget);
      await t.enterText(find.widgetWithText(TextField, '本机监听端口'), '42315');
      await t.tap(find.text('发送申请'));
      await t.pumpAndSettle();
      expect(d.calls.where((c) => c.$1 == 'ports.create').single.$2, {
        'name': '开发服务',
        'direction': 'local_to_remote',
        'local_port': 42315,
      });
      expect(find.text('待对端批准'), findsOneWidget);
      await t.tap(find.text('停止'));
      await t.pumpAndSettle();
      expect(find.text('已停止'), findsOneWidget);
      await t.tap(find.text('删除'));
      await t.pumpAndSettle();
      expect(find.text('暂无端口映射'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'incoming target asks for its own service port and discards a stale dialog',
    (t) async {
      final d = _Ports()
        ..sessionExtensions = {'ports'}
        ..sessionRole = 'host'
        ..sessionCapability = 'ports'
        ..sid = 'one'
        ..ready = true;
      d.rules.add({
        'rule_id': 'r',
        'name': '伙伴的请求',
        'direction': 'remote_to_local',
        'local_role': 'target',
        'created_here': false,
        'state': 'awaiting_local',
      });
      await t.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(body: PortsPage(d)),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('确认本机端口'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, '本机服务端口'), '8080');
      d.sid = 'two';
      d.changed();
      await t.pump();
      await t.tap(find.text('批准'));
      await t.pumpAndSettle();
      expect(d.calls.where((v) => v.$1 == 'ports.approve'), isEmpty);
      await t.tap(find.text('确认本机端口'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextField, '本机服务端口'), '8080');
      await t.tap(find.text('批准'));
      await t.pumpAndSettle();
      expect(find.text('已启用'), findsOneWidget);
      expect(d.calls.where((v) => v.$1 == 'ports.approve').single.$2, {
        'rule_id': 'r',
        'local_port': 8080,
        'remember': true,
      });
      await t.pumpWidget(const SizedBox());
    },
  );
}
