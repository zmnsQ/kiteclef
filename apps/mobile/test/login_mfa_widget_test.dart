import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/core/protocol/mobile_client.dart';
import 'package:remote_mobile/shell/account.dart';
import 'package:remote_mobile/shell/design.dart';
import 'package:remote_mobile/shell/login.dart';

const _masked = 's***@example.test';

class _Identity extends Fake implements DeviceIdentity {}

class _Account extends Account {
  final attempts = <(String, bool)>[];
  bool challengeRequired = true, registered = false, verified = false;
  int starts = 0, resends = 0, cancels = 0;
  int initialDelay = 3;
  Completer<Json>? resending;
  Object? verifyError;
  bool failSetup = false;
  Completer<void>? verification;

  @override
  Future<Json> registrationInstance(String endpoint) async => {
    'registration_mode': 'open',
  };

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
    starts++;
    registered = register;
    if (challengeRequired) {
      loginChallenge = {
        'challenge_id': 'challenge-$starts',
        'masked_email': _masked,
        'retry_after': initialDelay,
      };
    } else {
      verified = true;
      identity = _Identity();
    }
    notifyListeners();
  }

  @override
  Future<void> verifyLoginCode(
    String code, {
    required bool rememberDevice,
  }) async {
    attempts.add((code, rememberDevice));
    final current = loginChallenge;
    if (verification != null) await verification!.future;
    if (!identical(current, loginChallenge)) return;
    if (verifyError != null) throw verifyError!;
    if (failSetup) {
      loginChallenge = null;
      setNotice('无法恢复本机登录信息，请重新登录');
      throw StateError('设备初始化失败');
    }
    verified = true;
    identity = _Identity();
    loginChallenge = null;
    notifyListeners();
  }

  @override
  Future<Json> resendLoginCode() {
    resends++;
    return resending!.future;
  }

  @override
  void cancelLoginChallenge() {
    cancels++;
    loginChallenge = null;
    notifyListeners();
  }
}

Future<void> _mount(WidgetTester tester, _Account account) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(440, 1050);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: ListenableBuilder(
        listenable: account,
        builder: (context, _) => account.verified
            ? const Scaffold(body: Text('设备工作台'))
            : LoginPage(account: account),
      ),
    ),
  );
}

Finder _field(String label) => find.widgetWithText(TextField, label);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.pump();
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _login(WidgetTester t, _Account a) async {
  await _mount(t, a);
  await t.enterText(_field('邮箱'), 'secret.full@example.test');
  await t.enterText(_field('密码'), 'fixture-only');
  await _tap(t, find.widgetWithText(FilledButton, '登录'));
}

void main() {
  testWidgets(
    '202 replaces login with masked destination, preserves zeroes and defaults to remembering',
    (t) async {
      final a = _Account();
      await _login(t, a);
      expect(find.textContaining(_masked), findsOneWidget);
      expect(find.textContaining('secret.full@example.test'), findsNothing);
      expect(find.text('3 秒后重发'), findsOneWidget);
      expect(
        t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isTrue,
      );
      final verify = find.widgetWithText(FilledButton, '验证并登录');
      await t.enterText(_field('登录验证码'), '01234');
      expect(t.widget<FilledButton>(verify).onPressed, isNull);
      await t.enterText(_field('登录验证码'), '0a123456');
      expect(t.widget<TextField>(_field('登录验证码')).controller!.text, '012345');
      await _tap(t, verify);
      expect(a.attempts, [('012345', true)]);
      expect(find.text('设备工作台'), findsOneWidget);
    },
  );

  testWidgets(
    'wrong code retains the challenge and the user can opt out of device trust',
    (t) async {
      final a = _Account()
        ..verifyError = const ProtocolException('UNAUTHENTICATED');
      await _login(t, a);
      await _tap(t, find.text('记住此设备'));
      await t.enterText(_field('登录验证码'), '001111');
      await _tap(t, find.text('验证并登录'));
      expect(find.text('验证码无效或已过期，请重新输入或重发'), findsOneWidget);
      expect(a.attempts, [('001111', false)]);
      a.verifyError = null;
      await t.enterText(_field('登录验证码'), '002222');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(a.attempts.last, ('002222', false));
      expect(find.text('设备工作台'), findsOneWidget);
    },
  );

  testWidgets(
    'initial and subsequent retry_after suppress duplicate sends, including HTTP rate limits',
    (t) async {
      final a = _Account();
      await _login(t, a);
      await _tap(t, find.text('3 秒后重发'));
      expect(a.resends, 0);
      await t.pump(const Duration(seconds: 3));
      a.resending = Completer<Json>();
      await _tap(t, find.text('重新发送验证码'));
      await _tap(t, find.text('正在发送…'));
      expect(a.resends, 1);
      a.resending!.completeError(
        const ProtocolException('RATE_LIMITED', retryAfterMs: 1100),
      );
      await t.pump();
      expect(find.text('发送过于频繁，请稍后重试'), findsOneWidget);
      expect(find.text('2 秒后重发'), findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      await t.enterText(_field('登录验证码'), '111222');
      a.resending = Completer<Json>();
      await _tap(t, find.text('重新发送验证码'));
      a.resending!.complete({'retry_after': 5});
      await t.pump();
      expect(find.text('新验证码已发送'), findsOneWidget);
      expect(find.text('5 秒后重发'), findsOneWidget);
      expect(t.widget<TextField>(_field('登录验证码')).controller!.text, isEmpty);
      await _tap(t, find.byTooltip('返回登录'));
      expect(a.cancels, 1);
      expect(_field('邮箱'), findsOneWidget);
    },
  );

  testWidgets(
    'back cancels an outstanding resend and a later challenge ignores its reply',
    (t) async {
      final a = _Account()..initialDelay = 0;
      await _login(t, a);
      a.resending = Completer<Json>();
      await _tap(t, find.text('重新发送验证码'));
      await t.binding.handlePopRoute();
      await t.pump();
      expect(a.cancels, 1);
      a.initialDelay = 2;
      await _tap(t, find.widgetWithText(FilledButton, '登录'));
      a.resending!.complete({'retry_after': 50});
      await t.pump();
      expect(find.text('2 秒后重发'), findsOneWidget);
      expect(find.text('50 秒后重发'), findsNothing);
      expect(find.text('新验证码已发送'), findsNothing);
    },
  );

  testWidgets(
    'cancelling in-flight verification cannot finish autofill for a new login',
    (t) async {
      final a = _Account()..verification = Completer<void>();
      await _login(t, a);
      await t.enterText(_field('登录验证码'), '012345');
      await _tap(t, find.text('验证并登录'));
      expect(a.attempts.single, ('012345', true));
      await _tap(t, find.byTooltip('返回登录'));
      await _tap(t, find.widgetWithText(FilledButton, '登录'));
      t.testTextInput.log.clear();
      a.verification!.complete();
      await t.pump();
      expect(find.text('验证你的邮箱'), findsOneWidget);
      expect(
        t.testTextInput.log.where(
          (call) =>
              call.method == 'TextInput.finishAutofillContext' &&
              call.arguments == true,
        ),
        isEmpty,
      );
      expect(a.verified, isFalse);
    },
  );

  testWidgets(
    'cleared challenge and local setup failure restores credentials with actionable error',
    (t) async {
      final a = _Account()..failSetup = true;
      await _login(t, a);
      await t.enterText(_field('登录验证码'), '000123');
      await _tap(t, find.text('验证并登录'));
      expect(a.attempts.single, ('000123', true));
      expect(find.text('无法恢复本机登录信息，请重新登录'), findsOneWidget);
      expect(_field('邮箱'), findsOneWidget);
      await _tap(t, find.widgetWithText(FilledButton, '登录'));
      expect(find.text('验证你的邮箱'), findsOneWidget);
    },
  );

  testWidgets(
    'a challenge after successful registration returns to sign in; direct 200 stays on the existing path',
    (t) async {
      final a = _Account();
      await _mount(t, a);
      await _tap(t, find.text('注册'));
      await t.pump();
      await _tap(t, find.text('注册并登录'));
      expect(a.registered, isTrue);
      expect(find.text('验证你的邮箱'), findsOneWidget);
      await _tap(t, find.byTooltip('返回登录'));
      expect(find.text('连接你的设备'), findsOneWidget);
      a.challengeRequired = false;
      await _tap(t, find.widgetWithText(FilledButton, '登录'));
      expect(a.registered, isFalse);
      expect(find.text('验证你的邮箱'), findsNothing);
      expect(find.text('设备工作台'), findsOneWidget);
    },
  );
}
