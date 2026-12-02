import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/shell/account.dart';
import 'package:remote_mobile/shell/login.dart';

class RegistrationFixture extends Account {
  RegistrationFixture(this.policy);

  final Future<Json> Function(String endpoint) policy;
  final requests = <(String, String, String?)>[];
  final registrations = <(String, String?, String?)>[];
  final delivery = Completer<int>();
  Object? refusal;
  @override
  Future<Json> registrationInstance(String endpoint) => policy(endpoint);
  @override
  Future<int> requestRegistrationCode(
    String endpoint,
    String email, {
    String? inviteCode,
  }) {
    requests.add((endpoint, email, inviteCode));
    return delivery.future;
  }

  @override
  Future<void> login({
    required String endpoint,
    required String user,
    required String password,
    required String deviceName,
    bool register = false,
    String? inviteCode,
    String? emailCode,
  }) async {
    registrations.add((endpoint, inviteCode, emailCode));
    if (refusal != null) throw refusal!;
  }
}

Finder field(String name) => find.widgetWithText(TextField, name);
Future<void> click(WidgetTester t, Finder control) async {
  await t.ensureVisible(control);
  await t.tap(control);
  await t.pump();
}

Future<void> mount(WidgetTester t, Account a) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(440, 1050);
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(home: LoginPage(account: a)));
  await click(t, find.text('注册'));
  await t.pump();
}

void main() {
  testWidgets(
    'invite registration sends once, honors retry_after and preserves leading zeros',
    (t) async {
      final a = RegistrationFixture(
        (_) async => {
          'registration_mode': 'invite',
          'registration_email_verification': true,
        },
      );
      await mount(t, a);
      await click(t, find.text('获取验证码'));
      expect(find.text('请输入有效邮箱地址'), findsOneWidget);
      await t.enterText(field('邮箱'), 'User@example.test');
      await click(t, find.text('获取验证码'));
      expect(find.text('请先填写此服务的邀请码'), findsOneWidget);
      await t.enterText(field('邀请码（如服务端要求）'), 'INVITE');
      await click(t, find.text('获取验证码'));
      await click(t, find.text('发送中…'));
      expect(a.requests, [(a.server, 'user@example.test', 'INVITE')]);
      a.delivery.complete(3);
      await t.pump();
      expect(find.text('3 秒后重发'), findsOneWidget);
      await click(t, find.text('3 秒后重发'));
      await t.pump(const Duration(seconds: 1));
      expect(find.text('2 秒后重发'), findsOneWidget);
      await click(t, find.text('注册并登录'));
      expect(find.text('请输入 6 位邮箱验证码'), findsOneWidget);
      expect(a.registrations, isEmpty);
      await t.enterText(field('邮箱验证码'), '012345');
      a.refusal = const ProtocolException('FORBIDDEN');
      await click(t, find.text('注册并登录'));
      expect(a.registrations, [(a.server, 'INVITE', '012345')]);
      expect(find.textContaining('验证码无效或已过期'), findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      expect(find.text('获取验证码'), findsOneWidget);
    },
  );

  for (final flag in [null, false]) {
    testWidgets(
      'instance verification flag $flag preserves registration without a code',
      (t) async {
        final a = RegistrationFixture(
          (_) async => {
            'registration_mode': 'open',
            'registration_email_verification': ?flag,
          },
        );
        await mount(t, a);
        expect(field('邮箱验证码'), findsNothing);
        expect(find.text('获取验证码'), findsNothing);
        await click(t, find.text('注册并登录'));
        expect(a.registrations.single.$3, isNull);
        expect(a.requests, isEmpty);
      },
    );
  }

  testWidgets(
    'service switch discards stale policy and permits retry after lookup failure',
    (t) async {
      final initial = Completer<Json>();
      var fetches = 0;
      final a = RegistrationFixture((endpoint) async {
        if (!endpoint.contains('self.example')) return initial.future;
        if (fetches++ == 0) throw const ProtocolException('UNAVAILABLE');
        return {
          'registration_mode': 'open',
          'registration_email_verification': true,
        };
      });
      await mount(t, a);
      await click(t, find.byTooltip('连接设置'));
      await t.pump(const Duration(milliseconds: 400));
      await t.enterText(field('控制服务地址'), 'https://self.example/v1');
      await click(t, find.text('使用此设置'));
      await t.pump(const Duration(milliseconds: 400));
      await t.pump();
      expect(find.text('重新读取注册设置'), findsOneWidget);
      await click(t, find.text('重新读取注册设置'));
      initial.complete({'registration_mode': 'open'});
      await t.pump();
      expect(field('邮箱验证码'), findsOneWidget);
      await t.enterText(field('邮箱'), 'reader@example.test');
      await click(t, find.text('获取验证码'));
      a.delivery.completeError(const ProtocolException('RATE_LIMITED'));
      await t.pump();
      expect(find.text('验证码请求过于频繁，请稍后再试'), findsOneWidget);
      expect(a.requests.single, (
        'https://self.example/v1',
        'reader@example.test',
        null,
      ));
    },
  );
}
