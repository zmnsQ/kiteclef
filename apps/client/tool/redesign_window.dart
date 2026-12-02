// Test-only macOS entrypoint. The window contains the production DeskApp.
// capture_redesign.py owns the loopback service, window capture and credentials.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart' show DeskApp;
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';

Future<void> until(bool Function() ready, String step) async {
  final deadline = DateTime.now().add(const Duration(seconds: 45));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) throw StateError('Timed out: $step');
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
}

Element? keyed(String key) {
  Element? found;
  void visit(Element element) {
    if (found != null || !element.mounted) return;
    if (element.widget.key == Key(key)) {
      found = element;
    } else {
      element.visitChildElements(visit);
    }
  }

  final root = WidgetsBinding.instance.rootElement;
  if (root != null) visit(root);
  return found;
}

Future<void> tap(String key) async {
  await until(() => keyed(key) != null, key);
  final element = keyed(key)!;
  await Scrollable.ensureVisible(
    element,
    alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
  );
  await WidgetsBinding.instance.endOfFrame;
  final box = element.findRenderObject()! as RenderBox;
  final pos = box.localToGlobal(box.size.center(Offset.zero));
  // These events remain inside the fixture Flutter view.
  final binding = GestureBinding.instance;
  binding.handlePointerEvent(PointerDownEvent(position: pos, pointer: 42));
  binding.handlePointerEvent(PointerUpEvent(position: pos, pointer: 42));
  await Future<void>.delayed(const Duration(milliseconds: 350));
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final work = Directory(Platform.environment['RD_REDESIGN_DIR']!);
  final credentials = jsonDecode(
    await File('${work.path}/control.json').readAsString(),
  );
  final origin = Uri.parse(credentials['server'] as String);
  if (origin.scheme != 'https' || origin.host != '127.0.0.1') {
    throw StateError('The capture fixture requires loopback HTTPS');
  }
  final d = DeskController(
    initial: NodeConfig(
      bidirectional: true,
      name: '随身 MacBook',
      server: origin.toString(),
      ca: '${work.path}/ca.der',
      source: 'synthetic',
      inputBackend: 'echo',
      environment: {'RD_DATA_DIR': '${work.path}/viewer'},
    ),
  );
  runApp(DeskApp(controller: d));
  Future<void> capture(String label) async {
    await WidgetsBinding.instance.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await File('${work.path}/ready-$label').writeAsString('ready', flush: true);
    await until(() => File('${work.path}/saved-$label').existsSync(), label);
  }

  try {
    await until(() => d.isGuest && d.authenticated, 'temporary guest');
    await tap('nav-all-devices');
    await until(() => keyed('email') != null, 'login form');
    await capture('01-login');
    await tap('open-registration');
    await until(
      () => keyed('register-email-code') != null,
      'registration form',
    );
    if (keyed('register-invite') != null) {
      throw StateError(
        'The public registration form must not request an invitation',
      );
    }
    await capture('02-register');
    await tap('select-login');
    for (final pair in [('email', 'email'), ('password', 'password')]) {
      final field = keyed(pair.$1)!.widget as TextFormField;
      field.controller!.text = credentials[pair.$2] as String;
    }
    await tap('login');
    await until(
      () => d.signedIn && d.devices.length >= 3,
      'account device directory',
    );
    final peers = d.devices
        .where(
          (device) =>
              device['device_id'] != d.identity?['device_id'] &&
              device['presence'] == 'online',
        )
        .toList();
    if (peers.length < 2) {
      throw StateError('Two live peer endpoints are required');
    }
    final selected = peers.singleWhere((p) => p['display_name'] == '剪辑工作站');
    await tap('sidebar-device-${selected['device_id']}');
    await until(
      () => keyed('device-files') != null && keyed('device-terminal') != null,
      'target dock',
    );
    await capture('03-device-stage-dock');
    await tap('nav-all-devices');
    await until(
      () => keyed('device-terminal') == null && keyed('account-dialog') == null,
      'all devices',
    );
    await capture('04-all-devices');
    await d.logout();
    exit(0);
  } catch (error) {
    stderr.writeln(error);
    await d.logout();
    exit(1);
  }
}
