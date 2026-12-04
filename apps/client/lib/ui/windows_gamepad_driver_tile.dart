import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../state/desk_controller.dart';
import '../state/windows_gamepad_driver.dart';

Future<void> refreshReceiverGamepads(DeskController d, String? sid) async {
  if (sid == null ||
      d.sid != sid ||
      !d.ready ||
      !d.isSessionHost ||
      !d.sessionExtensions.contains('avinput') ||
      !d.scopes.contains('input') ||
      (d.gamepadStatus['sid'] == sid &&
          d.gamepadStatus['permitted'] == false)) {
    return;
  }
  // The node checks the receiving device's automatic mapping policy.
  await d.active('gamepad.devices', {'resume_auto': true});
}

/// Manual repair on the local Windows receiver.
class WindowsGamepadDriverTile extends StatefulWidget {
  const WindowsGamepadDriverTile({
    super.key,
    this.probe,
    this.install,
    this.onReady,
    this.canInstall,
  });

  final Future<String> Function()? probe, install;
  final Future<void> Function()? onReady;
  final bool Function()? canInstall;

  @override
  State<WindowsGamepadDriverTile> createState() => _DriverTileState();
}

class _DriverTileState extends State<WindowsGamepadDriverTile> {
  String state = 'checking';
  bool busy = true;
  static const installerLink =
      'https://github.com/nefarius/ViGEmBus/releases/tag/v1.22.0';
  bool linkCopied = false, showLink = false;

  Future<void> copyInstallerLink() async {
    try {
      await Clipboard.setData(const ClipboardData(text: installerLink));
      if (mounted) setState(() => linkCopied = true);
    } on PlatformException {
      if (mounted) setState(() => showLink = true);
    }
  }

  @override
  void initState() {
    super.initState();
    check();
  }

  Future<void> check() async {
    String result;
    try {
      result = await (widget.probe ?? WindowsGamepadDriver.local.probe)();
    } catch (_) {
      result = 'unavailable';
    }
    if (mounted) {
      setState(() {
        state = result;
        busy = false;
      });
    }
  }

  Future<void> handleAction() async {
    if (busy || widget.canInstall?.call() == false) return;
    final onReady = widget.onReady;
    final recheck = {
      'unavailable',
      'restart',
      'unconfirmed',
      'elevated',
    }.contains(state);
    setState(() {
      linkCopied = showLink = false;
      busy = true;
      state = recheck ? 'checking' : 'installing';
    });
    if (recheck) {
      await check();
      if (mounted && state == 'ready') await onReady?.call();
      return;
    }
    String result;
    try {
      result = await (widget.install ?? WindowsGamepadDriver.local.install)();
      if (!mounted) return;
      if (result == 'ready') {
        result =
            await (widget.probe ?? WindowsGamepadDriver.local.probe)() ==
                'ready'
            ? 'ready'
            : 'unconfirmed';
      }
    } catch (_) {
      result = 'failed';
    }
    if (!mounted) return;
    setState(() {
      state = result;
      busy = false;
    });
    if (result == 'ready') await onReady?.call();
  }

  @override
  Widget build(BuildContext context) {
    final description = switch (state) {
      'checking' => '正在检测本机驱动…',
      'missing' => '安装后，这台电脑可接收远端手柄。Windows 会请求管理员确认。',
      'installing' => '请在 Windows 管理员提示中确认安装。',
      'ready' => '本机已检测到可用驱动。',
      'restart' => '请重启 Windows，再检查驱动状态。',
      'cancelled' => '已取消安装，可重新发起。',
      'installer_unavailable' => '本机系统安装组件不可用，可从官方发布页手动安装。',
      'unavailable' => '暂时无法检测本机驱动。',
      'elevated' => '请退出并以普通用户身份打开筝序，再检查手柄驱动。',
      'unconfirmed' => '安装后尚未检测到可用驱动，请检查设备后重试。',
      _ => '安装未完成，请检查系统安装权限后重试。',
    };
    return ListTile(
      key: const Key('windows-gamepad-driver'),
      contentPadding: EdgeInsets.zero,
      title: const Text('本机虚拟手柄驱动 · ViGEmBus'),
      subtitle: state == 'installer_unavailable'
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(description),
                if (showLink) const SelectableText(installerLink),
                TextButton.icon(
                  onPressed: copyInstallerLink,
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(linkCopied ? '链接已复制' : '复制官方安装链接'),
                ),
              ],
            )
          : Text(description),
      trailing: state == 'ready' || busy
          ? null
          : OutlinedButton(
              key: const Key('windows-gamepad-driver-action'),
              onPressed: handleAction,
              child: Text(switch (state) {
                'missing' => '安装驱动',
                'unavailable' ||
                'restart' ||
                'unconfirmed' ||
                'elevated' => '重新检测',
                _ => '重试安装',
              }),
            ),
    );
  }
}
