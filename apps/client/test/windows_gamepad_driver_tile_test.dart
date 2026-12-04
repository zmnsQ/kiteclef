import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/avinput.dart';
import 'package:remote_desktop/ui/settings.dart';
import 'package:remote_desktop/ui/windows_gamepad_driver_tile.dart';

class _Host extends DeskController {
  final calls = <(String, Obj)>[];

  @override
  Future<Obj> active(String method, [Obj p = const {}]) async {
    calls.add((method, p));
    return {'sink_available': false, 'devices': [], 'permitted': true};
  }
}

void main() {
  final action = find.byKey(const Key('windows-gamepad-driver-action'));
  test(
    'only the same live receiver session may resume automatic mapping',
    () async {
      final d = _Host()
        ..sid = 'h'
        ..ready = true
        ..sessionRole = 'host'
        ..scopes = {'input'}
        ..sessionExtensions = {'avinput'};
      await refreshReceiverGamepads(d, null);
      await refreshReceiverGamepads(d, 'previous');
      d.sessionRole = 'viewer';
      await refreshReceiverGamepads(d, 'h');
      d.sessionRole = 'host';
      d.scopes.clear();
      await refreshReceiverGamepads(d, 'h');
      d.scopes.add('input');
      d.gamepadStatus = {'sid': 'h', 'permitted': false};
      await refreshReceiverGamepads(d, 'h');
      expect(d.calls, isEmpty);
      d.gamepadStatus = {};
      await refreshReceiverGamepads(d, 'h');
      expect(d.calls.single.$1, 'gamepad.devices');
      expect(d.calls.single.$2, {'resume_auto': true});
      d.dispose();
    },
  );
  testWidgets(
    'driver requires local click, cancellation is retryable, successful install reprobes before announcing ready',
    (t) async {
      var probes = 0, count = 0, ready = 0;
      final pending = Completer<String>();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WindowsGamepadDriverTile(
              probe: () async => ++probes == 1 ? 'missing' : 'ready',
              install: () async =>
                  ++count == 1 ? 'cancelled' : await pending.future,
              onReady: () async {
                ready++;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(count, 0);
      expect(find.text('安装驱动'), findsOneWidget);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(find.text('重试安装'), findsOneWidget);
      await t.tap(action);
      await t.pump();
      expect(action, findsNothing);
      expect(ready, 0);
      pending.complete('ready');
      await t.pumpAndSettle();
      expect((probes, count, ready), (2, 2, 1));
      expect(find.text('本机已检测到可用驱动。'), findsOneWidget);
    },
  );
  testWidgets(
    'restart, unavailable system installer, failed install, and inconclusive probe remain distinct',
    (t) async {
      for (final (result, phrase) in [
        ('restart', '重启 Windows'),
        ('installer_unavailable', '本机系统安装组件不可用'),
        ('failed', '安装未完成'),
        ('ready', '尚未检测'),
      ]) {
        var count = 0, ready = 0;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WindowsGamepadDriverTile(
                key: ValueKey(result),
                probe: () async => 'missing',
                install: () async {
                  count++;
                  return result;
                },
                onReady: () async {
                  ready++;
                },
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.tap(action);
        await t.pumpAndSettle();
        expect(find.textContaining(phrase), findsOneWidget, reason: result);
        expect(ready, 0);
        if (result == 'installer_unavailable') {
          String? copied;
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, (call) async {
                if (call.method == 'Clipboard.setData') {
                  copied = call.arguments['text'] as String?;
                }
                return null;
              });
          try {
            await t.tap(find.text('复制官方安装链接'));
            await t.pumpAndSettle();
            expect(
              copied,
              'https://github.com/nefarius/ViGEmBus/releases/tag/v1.22.0',
            );
            expect(find.text('链接已复制'), findsOneWidget);
          } finally {
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(SystemChannels.platform, null);
          }
        }
        if (result == 'restart' || result == 'ready') {
          await t.tap(action);
          await t.pumpAndSettle();
          expect(count, 1);
          expect(find.text('安装驱动'), findsOneWidget);
        }
      }
    },
  );
  testWidgets(
    'viewer with a missing remote driver never offers local install; Windows receiver does',
    (t) async {
      final d = _Host()
        ..sid = 'viewer'
        ..ready = true
        ..sessionRole = 'viewer'
        ..scopes = {'input'}
        ..sessionExtensions = {'avinput'};
      await t.pumpWidget(MaterialApp(home: Scaffold(body: GamepadControls(d))));
      await t.pumpAndSettle();
      expect(find.text('被控端虚拟手柄驱动不可用'), findsOneWidget);
      expect(find.byType(WindowsGamepadDriverTile), findsNothing);
      d
        ..sessionRole = 'host'
        ..sid = 'host';
      d.changed();
      await t.pumpAndSettle();
      expect(find.byType(WindowsGamepadDriverTile), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      d.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
  testWidgets(
    'Windows settings exposes the local driver before login or a session',
    (t) async {
      final d = DeskController();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              d,
              permissionPoll: null,
              permissionReader: () async => {},
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(d.authenticated, false);
      expect(d.sid, isNull);
      expect(find.byType(WindowsGamepadDriverTile), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      d.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
