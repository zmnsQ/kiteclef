import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:remote_mobile/updates/android_update.dart';
import 'package:remote_mobile/updates/semver.dart';

const endpoint = 'https://control.example';
const base = 'https://github.com/zmnsQ/kiteclef/releases/download/v2.0.0';
const arm = 'Kiteclef-android-arm64-v8a-release.apk';
const universal = 'Kiteclef-android-universal-release.apk';
const checksum = 'SHA256SUMS.txt';

Map<String, dynamic> instance({
  String version = '2.0.0',
  String armLink = '$base/$arm',
}) => {
  'latest_release': {
    'version': version,
    'tag': 'v$version',
    'release_url': 'https://github.com/zmnsQ/kiteclef/releases/tag/v$version',
    'notes': '改进了远程连接体验。',
    'downloads': {
      'macos_arm64': '$base/Darwin.dmg',
      'windows_arm64': '$base/win-arm64.exe',
      'windows_x64': '$base/win-x64.exe',
      'android_arm64': armLink,
      'android_universal': '$base/$universal',
    },
  },
};
Map<String, dynamic> github(List<String> names) => {
  'tag_name': 'v2.0.0',
  'body': '来自 GitHub 的说明',
  'assets': [
    for (final name in names)
      {
        'name': name,
        'url': 'https://api.github.com/assets/123',
        'browser_download_url': '$base/$name',
      },
  ],
};
AndroidUpdateService checker({
  String version = '1.0.0',
  String abi = 'arm64-v8a',
  Future<Map<String, dynamic>> Function(String)? local,
  Future<Map<String, dynamic>> Function()? remote,
  Duration timeout = const Duration(seconds: 5),
}) => AndroidUpdateService(
  readInstalled: () async => (version: version, abis: [abi]),
  readInstance: local ?? (_) async => instance(),
  readGithub: remote ?? () => throw StateError('unexpected fallback'),
  timeout: timeout,
);

void main() {
  test(
    'SemVer numeric ordering, prereleases, tag prefix, build metadata and invalid versions',
    () {
      final order = [
        '1.0.0-alpha',
        '1.0.0-alpha.1',
        '1.0.0-alpha.beta',
        '1.0.0-beta',
        '1.0.0-beta.2',
        '1.0.0-beta.11',
        '1.0.0-rc.1',
        '1.0.0',
        '1.0.10',
        '1.10.0',
        '12.0.0',
      ];
      for (var n = 1; n < order.length; n++) {
        expect(
          ReleaseVersion.parse(
            order[n],
          ).compareTo(ReleaseVersion.parse(order[n - 1])),
          greaterThan(0),
        );
      }
      expect(
        ReleaseVersion.parse(
          'v1.0.0+21',
        ).compareTo(ReleaseVersion.parse('1.0.0+22')),
        0,
      );
      for (final raw in [
        '1.0',
        '01.0.0',
        '1.0.0-01',
        'latest',
        '1.0.0-rc.',
        '1.0.0+',
      ]) {
        expect(() => ReleaseVersion.parse(raw), throwsFormatException);
      }
    },
  );

  test(
    'authoritative instance selects device APK and standard checksum without a GitHub call',
    () async {
      final a = await checker().check(endpoint),
          b = await checker(abi: 'x86_64').check(endpoint);
      expect(a!.apk.toString(), '$base/$arm');
      expect(a.arm64, isTrue);
      expect(b!.apk.toString(), '$base/$universal');
      expect(b.arm64, isFalse);
      expect(a.checksums.toString(), '$base/$checksum');
      expect(a.notes, contains('远程连接'));
      for (final v in ['2.0.0+12', '2.1.0']) {
        expect(await checker(version: v).check(endpoint), isNull);
      }
    },
  );

  test(
    'old instance or unconfigured server uses the actual GitHub APK and checksum asset URLs',
    () async {
      final calls = <String>[];
      final c = checker(
        local: (value) async {
          calls.add(value);
          return {};
        },
        remote: () async {
          calls.add('github');
          return github([
            universal,
            'Kiteclef-android-arm64-debug.apk',
            checksum,
            arm,
          ]);
        },
      );
      final a = await c.check(endpoint);
      expect(calls, [endpoint, 'github']);
      expect(a!.apk.toString(), '$base/$arm');
      expect(a.checksums.toString(), '$base/$checksum');
      calls.clear();
      await c.check('');
      expect(calls, ['github']);
      final universalOnly = checker(
        local: (_) async => {},
        remote: () async => github([universal, checksum]),
      );
      expect((await universalOnly.check(endpoint))!.arm64, isFalse);
    },
  );

  test(
    'unsafe URLs, missing checksum, or incompatible APK do not produce a download',
    () async {
      for (final url in [
        'http://site.example/a.apk',
        'intent://open',
        'https://account@site.example/x.apk',
        'file:///tmp/a.apk',
        'https://host.example\\@invalid.example/a.apk',
      ]) {
        await expectLater(
          checker(local: (_) async => instance(armLink: url)).check(endpoint),
          throwsFormatException,
        );
      }
      for (final names in [
        [arm],
        [arm, checksum],
      ]) {
        await expectLater(
          checker(
            abi: 'x86_64',
            local: (_) async => {},
            remote: () async => github(names),
          ).check(endpoint),
          throwsFormatException,
        );
      }
      await expectLater(
        checker(
          local: (_) async => {},
          remote: () async => github([arm]),
        ).check(endpoint),
        throwsFormatException,
      );
    },
  );

  test(
    'one time budget covers the whole check; a late result never triggers fallback',
    () async {
      final delayed = Completer<Map<String, dynamic>>();
      var fallbacks = 0;
      final c = checker(
        local: (_) => delayed.future,
        timeout: const Duration(milliseconds: 15),
        remote: () async {
          fallbacks++;
          return github([arm, checksum]);
        },
      );
      await expectLater(c.check(endpoint), throwsA(isA<TimeoutException>()));
      delayed.complete({});
      await Future<void>.delayed(Duration.zero);
      expect(fallbacks, 0);
    },
  );

  testWidgets('only user taps open HTTPS assets via the native channel', (
    t,
  ) async {
    const channel = MethodChannel('rd.mobile/native');
    final links = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'installedUpdateInfo') {
        return {
          'version': '1.2.3',
          'abis': ['arm64-v8a'],
        };
      }
      if (call.method == 'openUpdateUrl') {
        links.add(call.arguments['url'] as String);
        return null;
      }
      throw StateError('unexpected method');
    });
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final c = AndroidUpdateService(readInstance: (_) async => instance());
    late BuildContext ctx;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final dialog = androidUpdateCheck(ctx, endpoint, manual: true, service: c);
    await t.pumpAndSettle();
    expect(find.text('发现新版本 2.0.0'), findsOneWidget);
    expect(find.text('改进了远程连接体验。'), findsOneWidget);
    expect(links, isEmpty);
    await t.tap(find.text('SHA256SUMS.txt 校验清单'));
    await t.pumpAndSettle();
    await t.tap(find.text('下载 APK'));
    await t.pumpAndSettle();
    expect(links, ['$base/$checksum', '$base/$arm']);
    await t.tap(find.text('稍后'));
    await t.pumpAndSettle();
    await dialog;
  });

  testWidgets(
    'silent startup with an equal or unreachable release shows no dialog or snackbar',
    (t) async {
      late BuildContext ctx;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      await androidUpdateCheck(
        ctx,
        endpoint,
        manual: false,
        service: checker(version: '2.0.0+3'),
      );
      await androidUpdateCheck(
        ctx,
        endpoint,
        manual: false,
        service: checker(local: (_) => throw StateError('offline')),
      );
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      await androidUpdateCheck(
        ctx,
        endpoint,
        manual: true,
        service: checker(version: '2.0.1'),
      );
      await t.pump();
      expect(find.text('当前版本无需更新'), findsOneWidget);
    },
  );
}
