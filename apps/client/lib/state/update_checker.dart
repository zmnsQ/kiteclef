import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

typedef Json = Map<String, dynamic>;
typedef ReleaseReader = Future<Json> Function(Uri url);

const desktopVersion = '0.2.13';
final githubLatest = Uri.https(
  'api.github.com',
  '/repos/zmnsQ/kiteclef/releases/latest',
);

class ReleaseVersion implements Comparable<ReleaseVersion> {
  ReleaseVersion._(this.core, this.pre);
  final List<BigInt> core;
  final List<String> pre;
  static final _pattern = RegExp(
    r'^v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
  );
  static ReleaseVersion parse(String text) {
    final m = _pattern.firstMatch(text);
    if (m == null || m.end != text.length) throw const FormatException('版本号无效');
    final pre = m[4]?.split('.') ?? <String>[];
    if (pre.any((id) => RegExp(r'^0[0-9]+$').hasMatch(id))) {
      throw const FormatException('预发布版本号无效');
    }
    return ReleaseVersion._([
      for (var i = 1; i <= 3; i++) BigInt.parse(m[i]!),
    ], pre);
  }

  @override
  int compareTo(ReleaseVersion other) {
    for (var i = 0; i < 3; i++) {
      final c = core[i].compareTo(other.core[i]);
      if (c != 0) return c;
    }
    if (pre.isEmpty || other.pre.isEmpty) {
      return (pre.isEmpty ? 1 : 0) - (other.pre.isEmpty ? 1 : 0);
    }
    for (var i = 0; i < pre.length && i < other.pre.length; i++) {
      final a = pre[i], b = other.pre[i];
      if (a == b) continue;
      final digits = RegExp(r'^[0-9]+$');
      if (digits.hasMatch(a)) {
        return digits.hasMatch(b)
            ? BigInt.parse(a).compareTo(BigInt.parse(b))
            : -1;
      }
      return digits.hasMatch(b) ? 1 : a.compareTo(b);
    }
    return pre.length.compareTo(other.pre.length);
  }
}

Uri? releaseLink(dynamic raw) {
  final u = raw is String ? Uri.tryParse(raw) : null;
  return u != null &&
          u.scheme == 'https' &&
          u.host.isNotEmpty &&
          u.userInfo.isEmpty &&
          !u.authority.contains('@')
      ? u
      : null;
}

class DesktopRelease {
  const DesktopRelease(
    this.version,
    this.notes,
    this.page,
    this.download,
    this.sums,
  );
  final String version, notes;
  final Uri? page, download, sums;

  bool get supportsMacInstallation {
    final number = version.replaceFirst(RegExp(r'^v'), '');
    return RegExp(r'^\d+\.\d+\.\d+$').hasMatch(number) &&
        download?.toString() ==
            'https://github.com/zmnsQ/kiteclef/releases/download/v$number/Kiteclef-$number-macos-universal.dmg';
  }
}

enum UpdateStatus { available, current, unavailable }

typedef UpdateResult = ({UpdateStatus status, DesktopRelease? release});

class _ReleaseHttpError implements Exception {
  const _ReleaseHttpError(this.statusCode);
  final int statusCode;
}

class UpdateChecker {
  UpdateChecker({
    this.currentVersion = desktopVersion,
    this.read,
    String? platform,
  }) : platform =
           platform ??
           switch (Abi.current()) {
             Abi.macosArm64 => 'macos_arm64',
             Abi.macosX64 => 'macos_x64',
             Abi.windowsArm64 => 'windows_arm64',
             Abi.windowsX64 => 'windows_x64',
             _ => '',
           };
  final String currentVersion, platform;
  final ReleaseReader? read;
  static const timeout = Duration(seconds: 5);

  Future<Json> _read(Uri uri, String caPath) async {
    if (read != null) return read!(uri).timeout(timeout);
    final context = caPath.isEmpty
        ? null
        : (SecurityContext(withTrustedRoots: true)
            ..setTrustedCertificates(caPath));
    final client = HttpClient(context: context)
      ..connectionTimeout = timeout
      ..userAgent = 'Kiteclef-Desktop/$currentVersion';
    Future<Json> fetch() async {
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set('Accept', 'application/json');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw _ReleaseHttpError(response.statusCode);
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 1024 * 1024) {
          throw const FormatException('响应过大');
        }
        bytes.addAll(chunk);
      }
      return jsonDecode(utf8.decode(bytes)) as Json;
    }

    try {
      return await fetch().timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<Json> _readInstance(Uri uri, String ca) async {
    if (platform != 'macos_arm64' && platform != 'macos_x64') {
      return _read(uri, ca);
    }
    final scopedUri = uri.replace(
      queryParameters: {...uri.queryParameters, 'platform': 'macos'},
    );
    try {
      return await _read(scopedUri, ca);
    } on _ReleaseHttpError catch (e) {
      if (e.statusCode != HttpStatus.badRequest &&
          e.statusCode != HttpStatus.notFound) {
        rethrow;
      }
      // Older self-hosted control planes reject the platform selector.
      return _read(uri, ca);
    }
  }

  Future<UpdateResult> check(String server, {String ca = ''}) async {
    try {
      final base = Uri.parse(server.trim().replaceFirst(RegExp(r'/+$'), ''));
      final instance = await _readInstance(
        base.replace(path: '${base.path}/instance'),
        ca,
      );
      final raw = instance['latest_release'];
      final release = raw == null
          ? _github(await _read(githubLatest, ''))
          : _instance(raw as Json);
      if (ReleaseVersion.parse(release.version)
              .compareTo(ReleaseVersion.parse(currentVersion)) <=
          0) {
        return (status: UpdateStatus.current, release: null);
      }
      return (status: UpdateStatus.available, release: release);
    } catch (_) {
      return (status: UpdateStatus.unavailable, release: null);
    }
  }

  DesktopRelease _instance(Json raw) {
    final downloads = raw['downloads'] as Map? ?? {};
    final legacy = releaseLink(downloads['macos_arm64']);
    final universal =
        releaseLink(downloads['macos_universal']) ??
        (legacy != null && legacy.path.toLowerCase().endsWith('-universal.dmg')
            ? legacy
            : null);
    final download =
        (platform.startsWith('macos_') ? universal : null) ??
        releaseLink(downloads[platform]);
    return DesktopRelease(
      raw['version'] as String,
      raw['notes'] as String? ?? '',
      releaseLink(raw['release_url']),
      download,
      download?.resolve('SHA256SUMS.txt'),
    );
  }

  DesktopRelease _github(Json raw) {
    final files = <String, Uri>{};
    for (final item in (raw['assets'] as List? ?? []).whereType<Map>()) {
      final url = releaseLink(item['browser_download_url']);
      if (url != null && item['name'] is String) {
        files[(item['name'] as String).toLowerCase()] = url;
      }
    }
    final pattern = switch (platform) {
      'macos_arm64' => RegExp(
        r'(?:^|[-_.])(?:arm64|aarch64|apple[-_.]?silicon|universal)(?=[-_.]).*\.dmg$',
      ),
      'macos_x64' => RegExp(
        r'(?:^|[-_.])(?:x64|x86_64|intel|universal)(?=[-_.]).*\.dmg$',
      ),
      'windows_arm64' => RegExp(
        r'(?:^|[-_.])(?:arm64|aarch64)(?=[-_.]).*\.exe$',
      ),
      'windows_x64' => RegExp(
        r'(?:^|[-_.])(?:x64|x86_64|amd64)(?=[-_.]).*\.exe$',
      ),
      _ => null,
    };
    final universal = platform.startsWith('macos_')
        ? files.entries
              .where((f) => f.key.endsWith('-universal.dmg'))
              .firstOrNull
              ?.value
        : null;
    final file =
        universal ??
        (pattern == null
            ? null
            : files.entries
                  .where((f) => pattern.hasMatch(f.key))
                  .firstOrNull
                  ?.value);
    return DesktopRelease(
      raw['tag_name'] as String,
      raw['body'] as String? ?? '',
      releaseLink(raw['html_url']),
      file,
      files['sha256sums.txt'],
    );
  }
}
