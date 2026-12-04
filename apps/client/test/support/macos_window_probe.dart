// Run on a logged-in Mac with flutter run -d macos -t test/support/macos_window_probe.dart.
// Exercise the shipping Runner and Dart layout together, with no user account or remote input.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/ui/device_sidebar.dart';
import 'package:remote_desktop/ui/assist.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/session.dart';

class _ProbeDesk extends DeskController {
  _ProbeDesk({super.initial});
  @override
  Future<void> startGuest({bool force = false}) async {}
}

Future<void> waitFor(bool Function() test) async {
  final time = Stopwatch()..start();
  while (!test()) {
    if (time.elapsed > const Duration(seconds: 12)) {
      throw StateError('Expected window state timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 80));
  }
}

List<Element> elements() {
  final result = <Element>[];
  void collect(Element e) {
    result.add(e);
    e.visitChildren(collect);
  }

  collect(WidgetsBinding.instance.rootElement!);
  return result;
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final peer = Platform.environment['RD_WINDOW_TEST_PEER'];
  final config = NodeConfig.local();
  if (peer != null &&
      (Uri.parse(config.server).host != '127.0.0.1' ||
          Platform.environment['RD_IDENTITY_DIR'] == null)) {
    throw StateError('The native probe requires isolated loopback credentials');
  }
  final d = _ProbeDesk(initial: config);
  const channel = MethodChannel('dev.remotedesktop/session-window');
  runApp(DeskApp(controller: d, separateWindow: true, restoreOnStart: false));
  try {
    await WidgetsBinding.instance.endOfFrame;
    if (peer != null) {
      await d.login();
      if (!d.signedIn) throw StateError('Isolated node login failed');
    }
    for (var seq = 1; seq <= (peer == null ? 8 : 2); seq++) {
      if (peer == null) {
        d.sid = 'window-probe-$seq';
        d.sessionRole = 'viewer';
        d.connecting = true;
        d.changed();
      } else {
        await d.refresh();
        await d.connect(
          device: peer,
          grants: {'view'},
          mode: 'builtin.rtc',
          fallback: false,
        );
      }
      final sid = d.sid!;
      await waitFor(
        () => elements().any(
          (e) => e.widget is SessionPage && View.of(e).viewId != 0,
        ),
      );
      final viewers = elements().where((e) => e.widget is SessionPage);
      if (viewers.length != 1 ||
          !elements().any(
            (e) => e.widget is Scaffold && View.of(e).viewId == 0,
          )) {
        throw StateError('Primary workspace or independent canvas missing');
      }
      final canvas = View.of(viewers.single);
      final view = canvas.viewId;
      if (peer == null) {
        final width = seq.isOdd ? 3440 : 1080;
        final height = seq.isOdd ? 1440 : 1920;
        await channel.invokeMethod<void>('fit', {
          'sid': sid,
          'width': width,
          'height': height,
        });
        final screen = canvas.display.size / canvas.display.devicePixelRatio;
        await waitFor(() {
          final size = canvas.physicalSize / canvas.devicePixelRatio;
          return (size.aspectRatio - width / height).abs() < .02 &&
              (size.width >= screen.width * .80 ||
                  size.height >= screen.height * .80);
        });
        stdout.writeln(
          'Session $seq fits ${canvas.physicalSize / canvas.devicePixelRatio} pt on $screen for ${width}x$height',
        );
      }
      await channel.invokeMethod<void>('workspace', {'sid': sid});
      final sidebar =
          elements().singleWhere((e) => e.widget is DeviceSidebar).widget
              as DeviceSidebar;
      sidebar.onAssist();
      await waitFor(
        () => elements().any(
          (e) => e.widget is AssistPage && View.of(e).viewId == 0,
        ),
      );
      final raised = await channel.invokeMethod<int>('open', {'sid': sid});
      if (raised != view) throw StateError('Raise duplicated window');
      stdout.writeln(
        'Remote window $view and primary workspace 0 both rendered',
      );
      if (peer == null) {
        d.sid = null;
        d.connecting = false;
        d.changed();
      } else {
        await waitFor(
          () => elements().any(
            (e) => e.widget is Texture && View.of(e).viewId == view,
          ),
        );
        final deadline = Stopwatch()..start();
        while (true) {
          final stats = await d.nativeMedia?.stats();
          if (((stats?['presented_frames'] as num?) ?? 0) > 0) break;
          if (deadline.elapsed > const Duration(seconds: 12)) {
            throw StateError('Missing presented texture: $stats');
          }
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        stdout.writeln('Session $seq presented native video in window $view');
        await d.disconnect();
      }
      await waitFor(
        () =>
            WidgetsBinding.instance.platformDispatcher.views.length == 1 &&
            !elements().any((e) => e.widget is SessionPage),
      );
    }
    if (peer != null) await d.disconnectIdentity();
    stdout.writeln('Independent windows passed');
    exit(0);
  } catch (e, stack) {
    stderr.writeln('$e\n$stack');
    exit(1);
  }
}
