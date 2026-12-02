import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/protocol/mobile_client.dart';
import 'semver.dart';

const _channel = MethodChannel('rd.mobile/native');
const _github = 'https://api.github.com/repos/zmnsQ/kiteclef/releases/latest';

typedef InstalledAndroid = ({String version, List<String> abis});

class AndroidUpdateOffer {
  const AndroidUpdateOffer(
    this.installed,
    this.version,
    this.notes,
    this.apk,
    this.checksums,
    this.arm64,
  );
  final String installed, version, notes;
  final Uri apk, checksums;
  final bool arm64;
}

Uri _https(Object? value) {
  if (value is! String ||
      value.length > 4096 ||
      value.contains(RegExp(r'[\s\\]'))) {
    throw const FormatException('下载链接无效');
  }
  final uri = Uri.parse(value);
  if (uri.scheme != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasFragment) {
    throw const FormatException('下载链接无效');
  }
  return uri;
}

Future<InstalledAndroid> _installed() async {
  final info = await _channel.invokeMapMethod<String, dynamic>(
    'installedUpdateInfo',
  );
  return (
    version: info!['version'] as String,
    abis: List<String>.from(info['abis']),
  );
}

Future<Json> _githubRelease(HttpClient http) async {
  final request = await http.getUrl(Uri.parse(_github));
  request.followRedirects = false;
  request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
  request.headers.set(HttpHeaders.userAgentHeader, 'Kiteclef-Android');
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok) throw HttpException('更新服务暂不可用');
  final bytes = <int>[];
  await for (final chunk in response) {
    if (bytes.length + chunk.length > 1024 * 1024) {
      throw const FormatException('发布信息过大');
    }
    bytes.addAll(chunk);
  }
  return jsonDecode(utf8.decode(bytes)) as Json;
}

class AndroidUpdateService {
  const AndroidUpdateService({
    this.readInstalled = _installed,
    this.readInstance,
    this.readGithub,
    this.timeout = const Duration(seconds: 5),
  });
  final Future<InstalledAndroid> Function() readInstalled;
  final Future<Json> Function(String endpoint)? readInstance;
  final Future<Json> Function()? readGithub;
  final Duration timeout;

  Future<AndroidUpdateOffer?> check(String endpoint) async {
    MobileClient? instance;
    HttpClient? github;
    var expired = false;

    Future<AndroidUpdateOffer?> lookup() async {
      final device = await readInstalled();
      final installed = ReleaseVersion.parse(device.version);
      final arm = device.abis.isNotEmpty && device.abis.first == 'arm64-v8a';
      if (expired) return null;
      Object? release;
      if (endpoint.trim().isNotEmpty) {
        final Json body;
        if (readInstance != null) {
          body = await readInstance!(endpoint);
        } else {
          instance = MobileClient(Uri.parse(endpoint));
          body = await instance!.instance();
        }
        release = body['latest_release'];
      }
      if (expired) return null;
      if (release != null) {
        final manifest = release as Json;
        final version = ReleaseVersion.parse(manifest['version'] as String);
        if (version.compareTo(installed) <= 0) return null;
        final files = manifest['downloads'] as Json;
        final apk = _https(files[arm ? 'android_arm64' : 'android_universal']);
        return AndroidUpdateOffer(
          installed.text,
          version.text,
          manifest['notes'] as String,
          apk,
          apk.resolve('SHA256SUMS.txt'),
          arm,
        );
      }

      final Json manifest;
      if (readGithub != null) {
        manifest = await readGithub!();
      } else {
        github = HttpClient();
        manifest = await _githubRelease(github!);
      }
      if (manifest['draft'] == true || manifest['prerelease'] == true) {
        return null;
      }
      final version = ReleaseVersion.parse(manifest['tag_name'] as String);
      if (version.compareTo(installed) <= 0) return null;
      final assets = <String, Object?>{};
      for (final file in manifest['assets'] as List) {
        if (file is Json && file['name'] is String) {
          assets[(file['name'] as String).toLowerCase()] =
              file['browser_download_url'];
        }
      }
      String? apkFor(RegExp abi) {
        for (final name in assets.keys) {
          if (name.endsWith('.apk') &&
              !name.contains('debug') &&
              !name.contains('unsigned') &&
              !name.contains('profile') &&
              abi.hasMatch(name)) {
            return name;
          }
        }
        return null;
      }

      final armName = arm
          ? apkFor(RegExp(r'(^|[-_.])arm64(?:-v8a)?(?=[-_.])'))
          : null;
      final apkName = armName ?? apkFor(RegExp(r'(^|[-_.])universal(?=[-_.])'));
      return AndroidUpdateOffer(
        installed.text,
        version.text,
        (manifest['body'] as String?) ?? '',
        _https(assets[apkName]),
        _https(assets['sha256sums.txt']),
        armName != null,
      );
    }

    try {
      return await lookup().timeout(timeout);
    } finally {
      expired = true;
      instance?.close();
      github?.close(force: true);
    }
  }
}

Future<void> _open(Uri link) => _channel.invokeMethod<void>('openUpdateUrl', {
  'url': _https(link.toString()).toString(),
});

final _checks = <(AndroidUpdateService, String), Future<AndroidUpdateOffer?>>{};
bool _dialogOpen = false;
final _automaticPrompts = <(String, String)>{};

Future<void> androidUpdateCheck(
  BuildContext context,
  String endpoint, {
  required bool manual,
  AndroidUpdateService? service,
  Future<void> Function(Uri) openLink = _open,
}) async {
  if (service == null && !Platform.isAndroid) return;
  final checker = service ?? const AndroidUpdateService();
  final key = (checker, endpoint);
  final check = _checks.putIfAbsent(key, () => checker.check(endpoint));
  AndroidUpdateOffer? offer;
  try {
    offer = await check;
  } on TimeoutException {
    return;
  } catch (_) {
    if (manual && context.mounted) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('暂时无法检查更新，请稍后再试')));
    }
    return;
  } finally {
    if (identical(_checks[key], check)) _checks.remove(key);
  }
  if (!context.mounted) return;
  if (offer == null) {
    if (manual) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('当前版本无需更新')));
    }
    return;
  }
  if (_dialogOpen ||
      (!manual &&
          (WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.resumed ||
              ModalRoute.of(context)?.isCurrent == false ||
              _automaticPrompts.contains((endpoint, offer.version))))) {
    return;
  }
  _dialogOpen = true;
  _automaticPrompts.add((endpoint, offer.version));
  try {
    final release = offer;
    await showDialog<void>(
      context: context,
      builder: (_) => _UpdateDialog(release, openLink),
    );
  } finally {
    _dialogOpen = false;
  }
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog(this.release, this.openLink);
  final AndroidUpdateOffer release;
  final Future<void> Function(Uri) openLink;
  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool opening = false, failed = false;
  Future<void> _launch(Uri link) async {
    if (opening) return;
    setState(() {
      opening = true;
      failed = false;
    });
    try {
      await widget.openLink(link);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      if (mounted) setState(() => opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.release;
    return AlertDialog(
      scrollable: true,
      backgroundColor: Colors.white,
      title: Text('发现新版本 ${r.version}'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('当前版本 ${r.installed}  ·  ${r.arm64 ? 'ARM64' : '通用'} 安装包'),
          if (r.notes.trim().isNotEmpty) ...[
            const SizedBox(height: 12),
            SelectableText(r.notes.trim()),
          ],
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: opening ? null : () => _launch(r.checksums),
            icon: const Icon(Icons.verified_outlined, size: 18),
            label: const Text('SHA256SUMS.txt 校验清单'),
          ),
          if (failed) const Text('无法打开浏览器，请检查系统设置后重试。'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('稍后'),
        ),
        FilledButton(
          onPressed: opening ? null : () => _launch(r.apk),
          child: const Text('下载 APK'),
        ),
      ],
    );
  }
}
