import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_desktop/rpc/native_media.dart';
import 'package:remote_desktop/state/desk_controller.dart';
import 'package:remote_desktop/ui/session.dart';

class _Viewer extends DeskController {
  _Viewer(this.media) {
    ready = true;
    sid = 'approved-view';
  }
  final NativeMedia media;
  @override
  NativeMedia get nativeMedia => media;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.remotedesktop/windows-texture');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets(
    'Windows viewer submits the authenticated native texture to Flutter',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final calls = <String>[];
      var decoded = 0;
      const pipe = r'\\.\pipe\kiteclef-video-example';
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'open') {
          expect(call.arguments, {'mode': 'encoded'});
          return {
            'texture_id': 74,
            'environment': {'RD_NATIVE_MEDIA_PIPE': pipe},
          };
        }
        expect(call.arguments, {'texture_id': 74});
        if (call.method == 'stats') {
          return {
            'video_connected': true,
            'decoded_frames': decoded,
            'codec': 'hevc',
            'render_fps': 57.0,
            'fps': 59.9,
            'decode_ms': 1.25,
            'width': 1920,
            'height': 1080,
          };
        }
        expect(call.method, 'dispose');
        return null;
      });
      final media = (await NativeMedia.open())!;
      expect(media.environment['RD_NATIVE_MEDIA_PIPE'], pipe);
      final d = _Viewer(media)
        ..scopes = {'view'}
        ..stats = {
          'hud': {'path': 'relay', 'encode_ms': 3.5, 'network_ms': 24.0},
        };
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SessionPage(d))),
      );
      expect(tester.widget<Texture>(find.byType(Texture)).textureId, 74);
      expect(find.text('正在接收画面'), findsOneWidget);
      await tester.pump(const Duration(seconds: 9));
      await tester.pump();
      expect(find.textContaining('已连接，仍在等待第一帧'), findsOneWidget);
      expect(find.text('断开连接'), findsOneWidget);
      expect(d.ready, isTrue);
      decoded = 9;
      await tester.pump(const Duration(milliseconds: 510));
      await tester.pump();
      expect(find.textContaining('已连接，仍在等待第一帧'), findsNothing);
      await tester.tap(find.byKey(const Key('session-open-controls')));
      await tester.pump(const Duration(milliseconds: 220));
      expect(calls, contains('stats'));
      expect(find.text('Relay'), findsOneWidget);
      for (final field in [
        '编码 3.5 ms',
        '网络 24.0 ms',
        '解码 1.3 ms',
        '帧率 59.9 FPS',
        '分辨率 1920 × 1080',
      ]) {
        expect(find.text(field, findRichText: true), findsOneWidget);
      }
      expect(find.text('正在接收画面'), findsNothing);
      await tester.tap(find.byKey(const Key('session-display')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('原生纹理 · 1920 × 1080 · 解码 HEVC (H.265)'),
        findsOneWidget,
      );
      expect(find.text('主机未提供可切换的串流档位。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await media.dispose();
      await media.dispose();
      expect(calls.where((method) => method == 'dispose'), hasLength(1));
      expect(await media.stats(), isEmpty);
      d.dispose();
      debugDefaultTargetPlatformOverride = null;
    },
  );

  test(
    'an unavailable Windows hardware decoder permits the preview fallback',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'GPU_UNAVAILABLE');
      });
      expect(await NativeMedia.open(), isNull);
    },
  );
}
