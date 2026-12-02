import 'dart:async';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/flat_art.dart';
import 'package:remote_desktop/ui/login.dart';

class _DelayedNode implements NodeTransport {
  final calls = <String>[];
  var reply = Completer<Obj>();
  @override
  Stream<NodeEvent> get events => const Stream.empty();
  @override
  List<String> get diagnostics => [];
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'login' || method == 'account.register') {
      calls.add(method);
      return reply.future;
    }
    return method == 'devices.list' ? {'devices': []} : {};
  }

  @override
  Future<void> close() async {}
}

void main() {
  Future<DeskController> open(
    WidgetTester t,
    Size size, {
    _DelayedNode? node,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final d = DeskController(
      initial: NodeConfig(name: '工作室'),
      starter: (_) async => node ?? _DelayedNode(),
    );
    await t.pumpWidget(
      MaterialApp(
        theme: deskTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAccountLogin(context, d),
              child: const Text('打开账号窗口'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('打开账号窗口'));
    await t.pumpAndSettle();
    return d;
  }

  Future<void> press(WidgetTester t, Finder action) async {
    await t.ensureVisible(action);
    await t.tap(action);
    await t.pumpAndSettle();
  }

  testWidgets('Desktop artwork and account form share one dialog', (t) async {
    final d = await open(t, const Size(1080, 720));
    final artwork = find.byKey(const Key('auth-hero'));
    // T053: the hero is flat vector art, not a raster 3D render.
    expect(t.widget(artwork), isA<AuthHeroArt>());
    expect(
      find.descendant(of: artwork, matching: find.byType(Image)),
      findsNothing,
    );
    expect(
      t.getRect(artwork).right,
      lessThan(t.getRect(find.byKey(const Key('email'))).left),
    );
    expect(find.text('手中牵线，远端响应'), findsOneWidget);
    expect(
      Theme.of(t.element(artwork)).colorScheme.primary,
      const Color(0xffd63f2a),
    );
    expect(
      Theme.of(t.element(artwork)).scaffoldBackgroundColor,
      const Color(0xfff7f8fa),
    );
    await t.enterText(find.byKey(const Key('email')), 'desk@example.test');
    await press(t, find.byKey(const Key('open-registration')));
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      t
          .widget<TextFormField>(find.byKey(const Key('register-email')))
          .controller!
          .text,
      'desk@example.test',
    );
    await press(t, find.byKey(const Key('select-login')));
    expect(
      t.widget<TextFormField>(find.byKey(const Key('email'))).controller!.text,
      'desk@example.test',
    );
    await press(t, find.byKey(const Key('account-cancel')));
    expect(find.byKey(const Key('account-dialog')), findsNothing);
    expect(d.signedIn, isFalse);
    d.dispose();
  });

  testWidgets(
    'Compact registration and server settings remain reachable with the keyboard raised',
    (t) async {
      final d = await open(t, const Size(390, 700));
      expect(
        t.getRect(find.byKey(const Key('auth-hero'))).bottom,
        lessThan(t.getRect(find.byKey(const Key('email'))).top),
      );
      await press(t, find.byKey(const Key('open-registration')));
      t.view.viewInsets = const FakeViewPadding(bottom: 245);
      addTearDown(t.view.resetViewInsets);
      await t.pumpAndSettle();
      await press(t, find.byKey(const Key('auth-server-settings')));
      final field = find.byKey(const Key('server'));
      await t.enterText(field, 'http://example.invalid/v1');
      await press(t, find.text('保存'));
      expect(find.text('请输入以 /v1 结尾的 HTTPS 地址'), findsOneWidget);
      await press(t, find.text('取消').last);
      expect(find.byKey(const Key('register-email')), findsOneWidget);
      await press(t, find.text('返回登录'));
      await press(t, find.byKey(const Key('account-cancel')));
      expect(find.byKey(const Key('account-dialog')), findsNothing);
      expect(d.authenticated, false);
      expect(t.takeException(), isNull);
      d.dispose();
    },
  );
  testWidgets(
    'Pending registration and login resist repeated submission, Escape and switching',
    (t) async {
      final node = _DelayedNode();
      final d = await open(t, const Size(1040, 720), node: node);
      final reg = find.byKey(const Key('open-registration'));
      final create = find.byKey(const Key('submit-registration'));
      final signIn = find.byKey(const Key('login'));
      final close = find.byKey(const Key('account-cancel'));
      await t.enterText(find.byKey(const Key('email')), 'user@example.test');
      await press(t, reg);
      await t.enterText(
        find.byKey(const Key('register-password')),
        'test-only-password',
      );
      await t.tap(create);
      await t.tap(create);
      await t.pumpAndSettle();
      expect(node.calls, ['account.register']);
      t.view.physicalSize = const Size(550, 710);
      await t.pumpAndSettle();
      expect(
        t
            .widget<TextFormField>(find.byKey(const Key('register-password')))
            .controller!
            .text,
        'test-only-password',
      );
      await t.tap(close);
      await t.tap(find.byKey(const Key('select-login')));
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(create, findsOneWidget);
      node.reply.completeError(
        const RpcFailure('FORBIDDEN', 'invitation required'),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('服务器未开放注册'), findsOneWidget);
      node.reply = Completer();
      await press(t, create);
      node.reply.complete({});
      await t.pumpAndSettle();
      expect(node.calls, ['account.register', 'account.register']);
      expect(signIn, findsOneWidget);
      final pwd = find.byKey(const Key('password'));
      expect(t.widget<TextFormField>(pwd).controller!.text, isEmpty);
      await t.enterText(pwd, 'test-only-password');
      node.reply = Completer();
      await t.tap(signIn);
      await t.tap(signIn);
      await t.pumpAndSettle();
      await t.tap(close);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(signIn, findsOneWidget);
      expect(node.calls.where((s) => s == 'login'), hasLength(1));
      node.reply.completeError(
        const RpcFailure('UNAUTHENTICATED', 'incorrect'),
      );
      await t.pump();
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('account-login-error')), findsOneWidget);
      await press(t, find.text('返回登录'));
      expect(d.config.password, isEmpty);
      node.reply = Completer();
      await press(t, signIn);
      node.reply.complete({'device_id': 'a', 'public_key': 'public'});
      await t.pumpAndSettle();
      expect(d.signedIn, true);
      expect(find.byKey(const Key('account-dialog')), findsNothing);
      expect(node.calls, [
        'account.register',
        'account.register',
        'login',
        'login',
      ]);
      d.dispose();
    },
  );

  testWidgets(
    'Changing service clears drafts without sending either credential',
    (t) async {
      final node = _DelayedNode();
      final d = await open(t, const Size(1024, 720), node: node);
      final pass = find.byKey(const Key('password'));
      await t.enterText(pass, 'old-service-password');
      await press(t, find.byKey(const Key('open-registration')));
      final password = find.byKey(const Key('register-password')),
          invite = find.byKey(const Key('register-invite'));
      await t.enterText(password, 'other-test-password');
      await t.enterText(invite, 'test-code');
      await press(t, find.byKey(const Key('auth-server-settings')));
      await t.enterText(
        find.byKey(const Key('server')),
        'https://other.example.test/v1',
      );
      await press(t, find.text('保存'));
      expect(d.config.server, 'https://other.example.test/v1');
      expect(t.widget<TextFormField>(password).controller!.text, isEmpty);
      expect(t.widget<TextFormField>(invite).controller!.text, isEmpty);
      await press(t, find.byKey(const Key('select-login')));
      expect(t.widget<TextFormField>(pass).controller!.text, isEmpty);
      expect(node.calls, isEmpty);
      await press(t, find.byKey(const Key('account-cancel')));
      d.dispose();
    },
  );
}
