import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/login.dart';
import 'package:remote_desktop/ui/design.dart';

// A loopback mailbox. It accepts one test recipient and never forwards mail.
Future<void> receiveMail(
  SecureSocket socket,
  String expectedRecipient,
  Completer<String> delivered,
) async {
  final lines = socket
      .cast<List<int>>()
      .transform(utf8.decoder)
      .transform(const LineSplitter());
  final body = StringBuffer();
  bool readingData = false;
  socket.write('220 localhost fixture SMTP\r\n');
  try {
    await for (final line in lines) {
      if (readingData && line != '.') {
        body.writeln(line);
        continue;
      }
      if (readingData) {
        final code = RegExp(
          r'^([0-9]{6})$',
          multiLine: true,
        ).firstMatch(body.toString())?.group(1);
        if (code == null) throw StateError('SMTP fixture received no code');
        delivered.complete(code);
        readingData = false;
        socket.write('250 received\r\n');
      } else if (line.startsWith('EHLO ')) {
        socket.write('250-localhost\r\n250 AUTH PLAIN\r\n');
      } else if (line.startsWith('AUTH PLAIN ')) {
        socket.write('235 OK\r\n');
      } else if (line.startsWith('MAIL FROM:') ||
          line == 'RCPT TO:<$expectedRecipient>') {
        socket.write('250 OK\r\n');
      } else if (line == 'DATA') {
        readingData = true;
        socket.write('354 continue\r\n');
      } else if (line == 'QUIT') {
        socket.write('221 bye\r\n');
        break;
      } else {
        throw StateError('unexpected SMTP fixture command');
      }
    }
  } finally {
    await socket.close();
  }
}

void main() {
  LiveTestWidgetsFlutterBinding().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'Registration form verifies a live Go code through the Rust node and a loopback TLS mailbox',
    (tester) async {
      final client = Directory.current, root = client.parent.parent;
      final temp = await Directory.systemTemp.createTemp('rd-flutter-test-');
      addTearDown(() => temp.delete(recursive: true));
      Future<void> run(String command, List<String> args, String dir) async {
        final r = await Process.run(command, args, workingDirectory: dir);
        expect(r.exitCode, 0, reason: r.stderr.toString());
      }

      final suffix = Platform.isWindows ? '.exe' : '';
      final controlBinary = '${temp.path}/control$suffix';
      await Future.wait([
        run('go', [
          'build',
          '-o',
          controlBinary,
          './cmd/control',
        ], '${root.path}/services/control'),
        run('go', ['run', 'tool/local_ca.go', temp.path], client.path),
        run('cargo', ['build', '--locked', '-p', 'rd-host'], root.path),
      ]);
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      const email = 'mailbox@example.test';
      final certificates = SecurityContext()
        ..useCertificateChain('${temp.path}/server.pem')
        ..usePrivateKey('${temp.path}/server.key');
      final mailbox = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        certificates,
      );
      final delivered = Completer<String>();
      mailbox.listen((s) => unawaited(receiveMail(s, email, delivered)));
      addTearDown(mailbox.close);
      String randomSecret() => base64UrlEncode(
        List.generate(24, (_) => Random.secure().nextInt(256)),
      );
      final password = randomSecret(), inviteCode = randomSecret();
      final guestPassword = randomSecret();
      final control = await Process.start(
        controlBinary,
        [],
        includeParentEnvironment: false,
        environment: {
          for (final key in [
            'PATH',
            'SYSTEMROOT',
            'SystemRoot',
            'TMPDIR',
            'TMP',
            'TEMP',
            'HOME',
            'USERPROFILE',
          ])
            if (Platform.environment.containsKey(key))
              key: Platform.environment[key]!,
          'RD_REGISTRATION_EMAIL_VERIFICATION': 'true',
          'RD_SMTP_HOST': '127.0.0.1',
          'RD_SMTP_PORT': mailbox.port.toString(),
          'RD_SMTP_USERNAME': 'fixture@example.test',
          'RD_SMTP_PASSWORD': randomSecret(),
          'RD_SMTP_FROM': 'fixture@example.test',
          'RD_SMTP_CA_FILE': '${temp.path}/ca.pem',
          'CONTROL_ADDR': '127.0.0.1:$port',
          'SEED_EMAIL': 'seed@example.test',
          'SEED_PASSWORD': guestPassword,
          'REGISTRATION_MODE': 'invite',
          'REGISTRATION_INVITE_CODES': inviteCode,
          'TLS_CERT': '${temp.path}/server.pem',
          'TLS_KEY': '${temp.path}/server.key',
        },
      );
      final serverLog = control.stderr.transform(utf8.decoder).join();
      unawaited(control.stdout.drain<void>());
      addTearDown(() async {
        control.kill();
        await control.exitCode;
        await serverLog;
      });
      final ca = await File('${temp.path}/ca.pem').readAsBytes();
      final trust = SecurityContext()..setTrustedCertificatesBytes(ca);
      for (var i = 0; ; i++) {
        try {
          final s = await SecureSocket.connect(
            '127.0.0.1',
            port,
            context: trust,
          );
          s.destroy();
          break;
        } on SocketException {
          if (i == 100) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      await tester.binding.setSurfaceSize(const Size(1130, 760));
      tester.view.physicalSize = const Size(1130, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> waitFor(bool Function() condition, String label) async {
        final elapsed = Stopwatch()..start();
        while (!condition()) {
          if (elapsed.elapsed > const Duration(seconds: 15)) {
            fail('等待 $label 超时');
          }
          await tester.pump(const Duration(milliseconds: 35));
        }
      }

      final binaries =
          Platform.environment['CARGO_TARGET_DIR'] ?? '${root.path}/target';
      final registration = DeskController(
        initial: NodeConfig(
          bidirectional: true,
          name: 'Flutter Viewer',
          server: 'https://127.0.0.1:$port/v1',
          executable: '$binaries/debug/rd-host$suffix',
          ca: '${temp.path}/ca.der',
          environment: {
            'RD_IDENTITY_DIR': '${temp.path}/registration/identity',
            'RD_INBOX': '${temp.path}/registration/inbox',
          },
        ),
      );

      final d = registration;
      addTearDown(d.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: deskTheme(),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () => showAccountLogin(ctx, d),
                child: const Text('Account'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Account'));
      await tester.pumpAndSettle();
      Finder k(String name) => find.byKey(Key(name));
      await tester.tap(k('open-registration'));
      await tester.pumpAndSettle();
      await tester.enterText(k('register-email'), email);
      await tester.enterText(k('register-password'), password);
      await waitFor(
        () => k('register-email-code').evaluate().isNotEmpty,
        'registration policy',
      );
      Future<void> press(String button) async {
        final target = k(button);
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pump();
      }

      await tester.enterText(k('register-invite'), inviteCode);
      await press('send-registration-code');
      await waitFor(
        () =>
            delivered.isCompleted &&
            find.textContaining('验证码已发送至').evaluate().isNotEmpty,
        'mail delivery',
      );
      final code = await delivered.future;
      expect(RegExp(r'^[0-9]{6}$').hasMatch(code), true);
      final wrong = (code.startsWith('0') ? '1' : '0') + code.substring(1);
      await tester.enterText(k('register-email-code'), wrong);
      await press('submit-registration');
      await waitFor(
        () => find.textContaining('验证码无效或已过期').evaluate().isNotEmpty,
        'wrong code refused',
      );
      await tester.enterText(k('register-email-code'), code);
      await press('submit-registration');
      await waitFor(() => k('login').evaluate().isNotEmpty, 'Accepted signup');
      expect(d.signedIn, false);
      expect(
        tester.widget<TextFormField>(k('password')).controller!.text,
        isEmpty,
      );
      await tester.enterText(k('password'), password);
      await tester.tap(k('login'));
      await waitFor(
        () =>
            (d.signedIn && k('account-dialog').evaluate().isEmpty) ||
            (!d.busy && (d.error != null || d.loginChallenge != null)),
        'login completion or error',
      );
      expect(
        d.signedIn,
        isTrue,
        reason:
            'login failed: ${d.error ?? 'no error'}; '
            'login challenge: ${d.loginChallenge != null}; '
            'node stderr: ${d.diagnostics.join('\n')}',
      );
      expect(d.identity!['device_id'], isA<String>());
      await tester.pumpWidget(const SizedBox.shrink());
      await d.logout();
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
