import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/assist.dart';
import 'package:remote_desktop/ui/assistance_state.dart';
import 'package:remote_desktop/ui/devices.dart';

const localId = '00000000-0000-4000-8000-000000000001';
const peerId = '00000000-0000-4000-8000-000000000002';
final remoteDevice = <String, dynamic>{
  'device_id': peerId,
  'public_key': 'B' * 43,
  'display_name': '绘图工作站',
  'platform': 'windows',
  'presence': 'online',
};

class PairDesk extends DeskController {
  PairDesk({this.trusted, List<Obj>? calls})
    : attempts = calls ?? [],
      super(
        initial: NodeConfig(name: '本机测试', source: 'synthetic'),
      ) {
    identity = {'device_id': localId, 'public_key': 'A' * 43};
    devices = [remoteDevice];
  }
  String? trusted;
  final List<Obj> attempts;
  final rpcs = <String>[];
  final _tools = <(String, String), PairDesk>{};
  @override
  DeskController deviceTool(String peer, String capability) =>
      _tools.putIfAbsent((peer, capability), () => PairDesk(calls: attempts));
  @override
  void dispose() {
    for (final tool in _tools.values) {
      tool.dispose();
    }
    super.dispose();
  }

  bool incoming = true;
  @override
  bool get allowIncoming => authenticated && incoming;
  @override
  String? paired(String device) => trusted;
  @override
  Future<void> forgetPairing(String id) async {
    trusted = null;
  }

  @override
  Future<void> connect({
    required String device,
    String? key,
    required Set<String> grants,
    required String mode,
    required bool fallback,
    String? approval,
    String? grantId,
    String? capability,
    String? platform,
    Future<bool> Function()? confirmHandoff,
    Future<void> Function()? onHandoffStarted,
  }) async {
    attempts.add({
      'device': device,
      'scopes': grants,
      'key': key,
      'approval': approval,
      'grant': grantId,
      'capability': capability,
    });
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    rpcs.add(method);
    if (method == 'assist.create') {
      return {
        'code': '01234567',
        'expires_at': DateTime.now()
            .add(const Duration(minutes: 5))
            .toIso8601String(),
      };
    }
    if (method == 'assist.redeem') {
      return {
        'device': remoteDevice,
        'grant': {
          'grant_id': 'opaque-grant',
          'scopes': ['view', 'input'],
        },
        'verification': 'FINGERPRINT-TEST',
      };
    }
    return {};
  }
}

Future<void> layout(
  WidgetTester t,
  Widget child, {
  double width = 980,
  double height = 850,
}) async {
  t.view.physicalSize = Size(width, height);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(MaterialApp(home: Scaffold(body: child)));
  await t.pumpAndSettle();
}

void noSecrets(WidgetTester t) {
  final text = t
      .widgetList<Text>(find.byType(Text))
      .map((w) => w.data ?? w.textSpan?.toPlainText() ?? '')
      .join('\n');
  for (final v in [
    localId,
    peerId,
    'A' * 43,
    'B' * 43,
    'C' * 43,
    'FINGERPRINT-TEST',
    '公钥',
    '指纹',
    'Ed25519',
    '设备 ID',
  ]) {
    expect(text, isNot(contains(v)));
  }
  expect(find.byKey(const Key('pinned-key')), findsNothing);
}

void main() {
  for (final (width, columns) in <(double, int)>[
    (1100, 3),
    (725, 2),
    (395, 1),
  ]) {
    testWidgets('device cards use $columns columns at $width logical pixels', (
      t,
    ) async {
      final d = PairDesk();
      d.devices = [
        for (int n = 0; n < 3; n++)
          {
            ...remoteDevice,
            'device_id': 'peer-$n',
            'display_name': '测试设备 $n',
            'platform': ['macos', 'windows', 'linux'][n],
          },
      ];
      await layout(
        t,
        DevicesPage(d, onAssist: () {}),
        width: width,
        height: 1050,
      );
      final positions = [
        for (int n = 0; n < 3; n++) t.getTopLeft(find.text('测试设备 $n')),
      ];
      for (int n = 1; n < 3; n++) {
        if (n < columns) {
          expect(positions[n].dy, (positions.first.dy));
          expect(positions[n].dx, greaterThan(positions[n - 1].dx));
        } else {
          expect(positions[n].dy, greaterThan(positions.first.dy));
        }
      }
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    });
  }

  testWidgets(
    'one click connects an owned device without another dialog or a client supplied key',
    (t) async {
      final d = PairDesk();
      await layout(t, DevicesPage(d, onAssist: () {}));
      noSecrets(t);
      await t.tap(find.text('远程控制'));
      await t.pump();
      expect(d.attempts.single['device'], peerId);
      expect(d.attempts.single['scopes'], {'view', 'audio', 'input'});
      expect(d.attempts.single['key'], isNull);
      expect(find.byType(AlertDialog), findsNothing);
      await t.tap(find.byTooltip('传文件'));
      await t.pump();
      expect(d.attempts.last['scopes'], {'file.read', 'file.write'});
      expect(d.attempts.last['capability'], 'files');
      expect(d.openFilesOnConnect, isFalse);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );

  testWidgets(
    'eight digits produce one outbound invitation with the redeemed grant',
    (t) async {
      final d = PairDesk();
      await layout(t, AssistPage(d), width: 980);
      final first = t.getTopLeft(find.text('允许他人协助本机')),
          second = t.getTopLeft(find.text('远程协助他人'));
      expect(second.dx, greaterThan(first.dx));
      expect((second.dy - first.dy).abs(), lessThan(5));
      await t.enterText(find.byKey(const Key('assist-digits')), '01234567');
      await t.pump();
      await t.tap(find.byKey(const Key('assist-submit')));
      await t.pumpAndSettle();
      expect(d.rpcs, ['assist.redeem']);
      expect(d.attempts.single['grant'], 'opaque-grant');
      expect(d.attempts.single['scopes'], {'view', 'input'});
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已发起协助'), findsOneWidget);
      noSecrets(t);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );

  testWidgets(
    'approval shares only selected permissions; secrets stay out of the invitation',
    (t) async {
      final d = PairDesk();
      final request = <String, dynamic>{
        'sid': 'pending',
        'peer_key': 'B' * 43,
        'grant_id': 'opaque-grant',
        'verification': 'FINGERPRINT-TEST',
        'scopes': allScopes,
        'peer_name': '绘图工作站',
        'expires_at': DateTime.now()
            .add(const Duration(minutes: 1))
            .toIso8601String(),
      };
      d.invite = request;
      await layout(
        t,
        Builder(
          builder: (ctx) => TextButton(
            onPressed: () => showDialog<void>(
              context: ctx,
              builder: (_) => PairDialog(d, remoteDevice, invite: request),
            ),
            child: const Text('open'),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      noSecrets(t);
      expect(find.text('允许'), findsOneWidget);
      expect(find.text('拒绝'), findsOneWidget);
      await t.tap(find.widgetWithText(FilterChip, '键盘与鼠标'));
      await t.pump();
      await t.tap(find.byKey(const Key('pair-submit')));
      await t.pumpAndSettle();
      expect(d.attempts.single['approval'], 'pending');
      expect(d.attempts.single['scopes'], {'view', 'audio'});
      expect(d.attempts.single['key'], isNull);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );

  testWidgets(
    'changed identity blocks outgoing requests until the owner deliberately forgets the record',
    (t) async {
      final d = PairDesk(trusted: 'C' * 43);
      await layout(
        t,
        DevicesPage(d, onAssist: () {}, selectedDeviceId: peerId),
      );
      noSecrets(t);
      await t.tap(find.text('远程控制'));
      await t.pumpAndSettle();
      expect(d.attempts, isEmpty);
      expect(find.text(changedDeviceNotice), findsOneWidget);
      noSecrets(t);
      await t.tap(find.byTooltip('设备选项'));
      await t.pumpAndSettle();
      await t.tap(find.text('连接安全'));
      await t.pumpAndSettle();
      await t.tap(find.text('忘记这台设备'));
      await t.pumpAndSettle();
      expect(d.trusted, 'C' * 43);
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(d.trusted, 'C' * 43);
      await t.tap(find.byTooltip('设备选项'));
      await t.pumpAndSettle();
      await t.tap(find.text('连接安全'));
      await t.pumpAndSettle();
      await t.tap(find.text('忘记这台设备'));
      await t.pumpAndSettle();
      noSecrets(t);
      await t.tap(find.text('确认忘记'));
      await t.pumpAndSettle();
      expect(d.trusted, isNull);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );

  testWidgets(
    'local copy and assist share the live code; desktop and compact layouts remain usable',
    (t) async {
      final d = PairDesk();
      await layout(
        t,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showIdentity(context, d),
            child: const Text('本机信息'),
          ),
        ),
        width: 420,
        height: 850,
      );
      await t.tap(find.text('本机信息'));
      await t.pumpAndSettle();
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (m) async {
            if (m.method == 'Clipboard.setData') {
              copied = (m.arguments as Map)['text'] as String;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await t.tap(find.byKey(const Key('home-copy-code')));
      await t.pumpAndSettle();
      expect(copied, '01234567');
      expect(d.rpcs, ['assist.create']);
      await t.tap(find.widgetWithText(TextButton, '完成'));
      await t.pumpAndSettle();
      await t.pumpWidget(MaterialApp(home: Scaffold(body: AssistPage(d))));
      await t.pumpAndSettle();
      expect(
        t.getTopLeft(find.text('远程协助他人')).dy,
        greaterThan(t.getTopLeft(find.text('允许他人协助本机')).dy),
      );
      expect(find.text('复制协助码'), findsOneWidget);
      await t.tap(find.text('复制协助码'));
      await t.pumpAndSettle();
      expect(d.rpcs, ['assist.create']);
      d.incoming = false;
      d.changed();
      await t.pump();
      expect(AssistanceState.of(d).live, isFalse);
      noSecrets(t);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      d.dispose();
    },
  );
}
