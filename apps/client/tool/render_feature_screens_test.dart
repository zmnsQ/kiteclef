// Opt-in renderer. The companion Python harness supplies private loopback captures.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/main.dart';
import 'package:remote_desktop/rpc/node_rpc_client.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/design.dart';
import 'package:remote_desktop/ui/terminal.dart';

class _Replay extends DeskController {
  _Replay(this.data)
    : super(
        initial: NodeConfig(email: 'studio@example.test', name: '工作室 Mac'),
      ) {
    identity = data['host'];
    devices = List<Obj>.from(data['devices']);
    peer = data['viewer']['device_id'];
    peerDisplayName = '移动工作站';
    sessionRole = 'host';
    sid = data['sid'];
    scopes = Set<String>.from(data['scopes']);
    sessionExtensions = {'files', 'ports', 'usb', 'avinput', 'rd.term.v1'};
    ready = true;
  }
  final Obj data;
  @override
  Future<Obj> active(String method, [Obj p = const {}]) async {
    switch (method) {
      case 'fs.status':
      case 'fs.list':
        return data['$method.${p['side']}'];
      case 'fs.job':
        return {'state': 'idle'};
      case 'ports.list':
      case 'mic.status':
      case 'gamepad.status':
      case 'terminal.list':
        return data[method];
      case 'terminal.resize':
      case 'terminal.attach':
        return {
          'term': (data['terminal.list']['tabs'] as List).firstWhere(
            (t) => t['term_id'] == p['term_id'],
          ),
        };
      case 'terminal.detach':
        return {'term_id': p['term_id']};
      case 'usb.status':
      case 'usb.refresh':
        // Read-only fixtures. No physical USB inventory or serials are collected.
        return {
          'local': {
            'system': 'macos',
            'can_import': false,
            'can_export': false,
            'devices': [
              {'name': 'USB 音频接口 · 样例', 'bus_id': null},
            ],
          },
          'remote': [
            {'name': 'USB 手柄 · 样例', 'bus_id': null},
          ],
          'published': false,
          'offered': [],
          'requests': [],
          'waiting': [],
          'imports': [],
          'mounts': [],
        };
      default:
        throw StateError('Unexpected screenshot RPC $method');
    }
  }
}

Future<void> _fonts() async {
  final path = Platform.environment['RD_SCREEN_CJK'];
  if (path == null) throw StateError('Chinese font path missing');
  final chinese = ByteData.sublistView(await File(path).readAsBytes());
  Future<void> load(String family, ByteData data) async {
    final loader = FontLoader(family)..addFont(Future.value(data));
    await loader.load();
  }

  final latin = ByteData.sublistView(
    await File('/System/Library/Fonts/SFNS.ttf').readAsBytes(),
  );
  final mono = ByteData.sublistView(
    await File('/System/Library/Fonts/SFNSMono.ttf').readAsBytes(),
  );
  await load('Inter', latin);
  await load('Roboto', chinese);
  await load('PingFang SC', chinese);
  // flutter_tester disables its CoreText fallback. Explicitly register the
  // default macOS UI family used when a button has no inherited font.
  await load('.AppleSystemUIFont', chinese);
  await load('FlutterTest', chinese);
  await load('Ahem', chinese);
  final console = FontLoader('monospace')
    ..addFont(Future.value(mono))
    ..addFont(Future.value(chinese));
  await console.load();
  await load(
    'MaterialIcons',
    await rootBundle.load('fonts/MaterialIcons-Regular.otf'),
  );
}

void main() {
  final file = Platform.environment['RD_SCREEN_SNAPSHOTS'],
      destination = Platform.environment['RD_SCREEN_OUTPUT'];
  testWidgets(
    'Render final desktop features from an authorized local RTC session',
    (t) async {
      await t.runAsync(_fonts);
      final data = jsonDecode(File(file!).readAsStringSync()) as Obj;
      final d = _Replay(data);
      const size = Size(1280, 800);
      await t.binding.setSurfaceSize(size);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final boundary = GlobalKey();
      Future<void> pumpFrames() async {
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();
      }

      Future<void> shot(String name) async {
        await pumpFrames();
        // FilledButton can supply a standalone TextStyle without the app's
        // font fallback. flutter_tester disables native fallback, so supply
        // the same CoreText face the macOS engine would use for these labels.
        final labels = find.descendant(
          of: find.byWidgetPredicate((w) => w is FilledButton),
          matching: find.byType(RichText),
        );
        for (final element in labels.evaluate()) {
          final paragraph = element.renderObject;
          if (paragraph is! RenderParagraph) continue;
          final span = paragraph.text;
          if (span is! TextSpan ||
              !RegExp(r'[一-龥]').hasMatch(span.toPlainText())) {
            continue;
          }
          paragraph.text = TextSpan(
            text: span.text,
            children: span.children,
            style: (span.style ?? const TextStyle()).copyWith(
              fontFamily: 'PingFang SC',
              fontFamilyFallback: const ['PingFang SC'],
            ),
          );
        }
        await t.pump();
        expect(t.takeException(), isNull);
        final surface =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 1.5);
          final buffer = await image.toByteData(format: ui.ImageByteFormat.png);
          if (buffer == null) throw StateError('Could not encode screenshot');
          await File('$destination/$name.png').writeAsBytes(
            buffer.buffer.asUint8List(
              buffer.offsetInBytes,
              buffer.lengthInBytes,
            ),
            flush: true,
          );
          image.dispose();
        });
      }

      await t.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: DeskApp(controller: d),
        ),
      );
      await pumpFrames();
      await t.tap(find.byKey(const Key('incoming-tools')));
      await pumpFrames();
      await t.tap(find.text('打开传输中心'));
      await pumpFrames();
      await t.tap(find.byKey(const Key('open-file-browser')));
      await pumpFrames();
      expect(find.text('镜头清单.csv'), findsOneWidget);
      await t.tap(find.text('镜头清单.csv'));
      await shot('03-dual-pane-files');
      await t.tap(find.byTooltip('关闭文件管理'));
      await pumpFrames();
      await t.tap(find.byTooltip('关闭').last);
      await pumpFrames();
      await t.tap(find.byKey(ValueKey('sidebar-device-${d.peer}')));
      await pumpFrames();
      await t.tap(find.byKey(const Key('device-ports')));
      await pumpFrames();
      expect(find.text('审片预览服务'), findsOneWidget);
      expect(find.text('本地交付预览'), findsOneWidget);
      await shot('04-bidirectional-ports');
      await t.tap(find.byTooltip('关闭').last);
      await pumpFrames();
      await t.tap(find.byTooltip('更多设备功能'));
      await pumpFrames();
      await t.tap(find.text('外设与 USB/IP'));
      await pumpFrames();
      expect(find.text('USB 手柄 · 样例'), findsOneWidget);
      await shot('05a-peripherals');
      await t.tap(find.byTooltip('关闭').last);
      await pumpFrames();
      await t.tap(find.byKey(const Key('incoming-tools')));
      await pumpFrames();
      await t.tap(find.text('麦克风接收设置'));
      await pumpFrames();
      expect(find.text('接收对方麦克风'), findsOneWidget);
      await shot('05b-microphone');
      await t.tap(find.byTooltip('关闭').last);
      await pumpFrames();
      d.sid = null;
      d.ready = false;
      d.sessionRole = null;
      d.changed();
      await pumpFrames();
      await t.tap(find.byKey(const Key('device-seamless')));
      await pumpFrames();
      expect(find.text('申请融合桌面'), findsOneWidget);
      await shot('07-seamless-entry');

      final events = StreamController<NodeEvent>.broadcast(sync: true);
      final sessionId = data['sid'] as String;
      await t.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            theme: deskTheme(),
            debugShowCheckedModeBanner: false,
            home: Scaffold(
              body: SafeArea(
                child: TerminalConsole(
                  sid: sessionId,
                  events: events.stream,
                  rpc: d.active,
                ),
              ),
            ),
          ),
        ),
      );
      await pumpFrames();
      await t.tap(find.text('连接验收'));
      await pumpFrames();
      final tabs = data['terminal.list']['tabs'] as List;
      final active = tabs.last['term_id'];
      for (final frame in data['term.output'] as List) {
        if (frame['term_id'] == active) {
          events.add(
            NodeEvent('terminal.output', Map<String, dynamic>.from(frame)),
          );
        }
      }
      await pumpFrames();
      expect(find.text('挂到后台'), findsOneWidget);
      expect(find.text('关闭标签'), findsOneWidget);
      await shot('06-terminal-tabs');
      await t.tap(find.text('关闭标签'));
      await pumpFrames();
      expect(find.text('保持后台运行'), findsOneWidget);
      expect(find.text('彻底结束'), findsOneWidget);
      await shot('06b-terminal-close');
      await t.tap(find.text('取消'));
      await pumpFrames();
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
      await events.close();
      d.dispose();
    },
    skip: file == null || destination == null,
  );
}
