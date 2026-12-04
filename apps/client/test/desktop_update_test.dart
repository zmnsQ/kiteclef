import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_desktop/state/update_checker.dart';

void main() {
  test(
    'published version matches pubspec and SemVer ordering ignores build',
    () {
      expect(
        File('pubspec.yaml').readAsStringSync(),
        contains('version: $desktopVersion+'),
      );
      final versions = [
        '1.0.0-alpha',
        '1.0.0-alpha.1',
        '1.0.0-alpha.beta',
        '1.0.0-beta',
        '1.0.0-beta.2',
        '1.0.0-beta.11',
        '1.0.0-rc.1',
        'v1.0.0',
        '1.0.1',
      ];
      for (var i = 1; i < versions.length; i++) {
        expect(
          ReleaseVersion.parse(versions[i - 1])
              .compareTo(ReleaseVersion.parse(versions[i])),
          isNegative,
        );
      }
      expect(
        ReleaseVersion.parse('v1.0.0+12')
            .compareTo(ReleaseVersion.parse('1.0.0+1')),
        0,
      );
      for (final v in ['1.0', '01.0.0', '1.0.0-01', '1.0.0+']) {
        expect(() => ReleaseVersion.parse(v), throwsFormatException);
      }
    },
  );

  const server = 'https://desk.example/v1/';
  for (final platform in [
    'macos_arm64',
    'macos_x64',
    'windows_arm64',
    'windows_x64',
  ]) {
    test('instance release and checksum for $platform', () async {
      final checker = UpdateChecker(
        platform: platform,
        read: (uri) async {
          expect(uri.path, '/v1/instance');
          expect(
            uri.queryParameters,
            platform.startsWith('macos_') ? {'platform': 'macos'} : isEmpty,
          );
          return {
            'latest_release': {
              'version': 'v0.3.1',
              'notes': '修复',
              'release_url': 'https://updates.test/release',
              'downloads': {platform: 'https://updates.test/v0.3.1/$platform'},
            },
          };
        },
      );
      final result = await checker.check(server);
      expect(result.status, UpdateStatus.available);
      expect(result.release?.download?.path, '/v0.3.1/$platform');
      expect(result.release?.sums?.path, '/v0.3.1/SHA256SUMS.txt');
    });
  }

  test(
    'empty instance falls back to GitHub and selects exact architecture',
    () async {
      final requests = <Uri>[];
      for (final entry in {
        'windows_arm64': 'arm64.exe',
        'windows_x64': 'x64.exe',
        'macos_arm64': 'macos-arm64.dmg',
      }.entries) {
        requests.clear();
        final checker = UpdateChecker(
          platform: entry.key,
          read: (uri) async {
            requests.add(uri);
            if (uri != githubLatest) return {};
            return {
              'tag_name': 'v0.3.1',
              'assets': [
                for (final name in [
                  'Kiteclef-x64.exe',
                  'Kiteclef-arm64.exe',
                  'Kiteclef-macos-arm64.dmg',
                  'SHA256SUMS.txt',
                ])
                  {
                    'name': name,
                    'browser_download_url': 'https://dl.test/$name',
                  },
              ],
            };
          },
        );
        final result = await checker.check(server);
        expect(result.release?.download?.path, '/Kiteclef-${entry.value}');
        expect(result.release?.sums?.path, '/SHA256SUMS.txt');
        expect(requests, [
          Uri.parse(
            entry.key == 'macos_arm64'
                ? 'https://desk.example/v1/instance?platform=macos'
                : 'https://desk.example/v1/instance',
          ),
          githubLatest,
        ]);
      }
    },
  );

  for (final code in [400, 404, 503]) {
    test('Mac instance HTTP $code uses only the applicable fallback', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = <String>[];
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        requests.add(request.uri.toString());
        if (request.uri.hasQuery) {
          request.response.statusCode = code;
        } else {
          request.response.write('{"latest_release":{"version":"9.0.0"}}');
        }
        await request.response.close();
      });
      final result = await UpdateChecker(platform: 'macos_arm64')
          .check('http://127.0.0.1:${server.port}/v1');
      expect(requests, [
        '/v1/instance?platform=macos',
        if (code != 503) '/v1/instance',
      ]);
      expect(
        result.status,
        code == 503 ? UpdateStatus.unavailable : UpdateStatus.available,
      );
    });
  }

  test('current, earlier and unreachable versions produce no offer', () async {
    for (final version in [desktopVersion, '0.1.9']) {
      final result = await UpdateChecker(
        read: (_) async => {
          'latest_release': {'version': version},
        },
      ).check(server);
      expect(result.status, UpdateStatus.current);
    }
    expect(
      (await UpdateChecker(
        read: (_) async => throw const SocketException('offline'),
      ).check(server)).status,
      UpdateStatus.unavailable,
    );
    for (final url in [
      'file:///tmp/run',
      'http://example.test',
      'https://someone@example.test/file',
    ]) {
      expect(releaseLink(url), isNull);
    }
  });
}
