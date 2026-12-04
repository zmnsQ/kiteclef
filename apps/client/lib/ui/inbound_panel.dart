import 'avinput.dart';
import 'desktop_tools.dart';
import 'session_tool.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import '../state/session_clipboard.dart';
import 'design.dart';
import 'host_display.dart';

const _channel = MethodChannel('dev.remotedesktop/incoming-panel');
const _labels = {
  'mic': '接收对端麦克风',
  'input': '键盘与鼠标',
  'clipboard': '剪贴板',
  'file': '文件传输',
  'privacy': '防窥遮罩',
  'mute': '本机静音',
  'input_lock': '锁定本机键鼠',
};

class InboundWorkspace extends StatefulWidget {
  const InboundWorkspace(
    this.d, {
    super.key,
    required this.child,
    required this.onFiles,
  });
  final DeskController d;
  final Widget child;
  final VoidCallback onFiles;
  @override
  State<InboundWorkspace> createState() => _InboundWorkspaceState();
}

class _InboundWorkspaceState extends State<InboundWorkspace> {
  DeskController get d => widget.d;
  final bool nativeAvailable =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows;
  SessionClipboard? clipboard;
  String? shown, attempted, lastPayload, menuSession;
  bool collapsed = true;
  Timer? clock;
  Future<void> queue = Future.value();
  int version = 0;
  bool scheduled = false;

  @override
  void initState() {
    super.initState();
    if (nativeAvailable) _channel.setMethodCallHandler(_nativeAction);
    d.addListener(_schedule);
    _schedule();
  }

  @override
  void dispose() {
    d.removeListener(_schedule);
    clock?.cancel();
    clipboard?.dispose();
    final id = attempted;
    version++;
    if (nativeAvailable) {
      _channel.setMethodCallHandler(null);
      if (id != null) unawaited(queue.then((_) => _hide(id)));
    }
    super.dispose();
  }

  void _schedule() {
    if (scheduled) return;
    scheduled = true;
    scheduleMicrotask(() {
      scheduled = false;
      if (mounted) _sync();
    });
  }

  Future<void> _hide(String id) async {
    try {
      await _channel.invokeMethod('hide', {'sid': id, 'generation': 1});
    } on PlatformException {
      return; // The native window may already have closed.
    } on MissingPluginException {
      return;
    }
  }

  void _sync() {
    final current = d.hasInbound ? d.sid : null;
    if (attempted != current) {
      final old = attempted;
      clipboard?.dispose();
      clipboard = null;
      clock?.cancel();
      clock = null;
      attempted = current;
      shown = null;
      lastPayload = null;
      collapsed = true;
      ++version;
      if (old != null && nativeAvailable) queue = queue.then((_) => _hide(old));
      if (current != null) {
        clipboard = SessionClipboard(d);
        clock = Timer.periodic(const Duration(seconds: 1), (_) {
          if (mounted && shown == null) setState(() {});
        });
      }
      setState(() {});
    }
    if (current == null || !nativeAvailable) return;
    final state = _snapshot(), key = jsonEncode(state);
    if (lastPayload == key) return;
    lastPayload = key;
    final stamp = ++version;
    queue = queue.then((_) async {
      if (!mounted || d.sid != current || stamp != version) return;
      var accepted = false;
      try {
        final method =
            defaultTargetPlatform == TargetPlatform.windows && shown != current
            ? 'show'
            : 'update';
        accepted = await _channel.invokeMethod<bool>(method, state) == true;
      } on PlatformException {
        accepted = false;
      } on MissingPluginException {
        accepted = false;
      }
      if (mounted &&
          stamp == version &&
          d.sid == current &&
          shown != (accepted ? current : null)) {
        setState(() => shown = accepted ? current : null);
      }
    });
  }

  Map<String, bool> _control(String name) => switch (name) {
    'input' || 'clipboard' || 'file' => {
      'available': d.mayChangeGrant(name),
      'enabled': d.grantEnabled(name),
    },
    'mic' => {
      'available':
          d.ready &&
          d.sessionExtensions.contains('avinput') &&
          d.scopes.contains('audio'),
      'enabled': d.micStatus['enabled'] == true,
    },
    'privacy' => {'available': d.mask || d.canHideHost, 'enabled': d.mask},
    'mute' => {'available': d.mute || d.canMuteHost, 'enabled': d.mute},
    'input_lock' => {
      'available':
          (d.inputLocked || d.canLockHostInputs) && !d.changingInputLock,
      'enabled': d.inputLocked,
    },
    _ => {'available': false, 'enabled': false},
  };
  String get toolSummary => [
    if (d.scopes.contains('terminal') &&
        d.sessionExtensions.contains('rd.term.v1'))
      '终端 ${d.terminalStatus['attached'] ?? 0}',
    if (d.scopes.contains('seamless') &&
        d.sessionExtensions.contains('rd.seamless.v1'))
      '共享窗口 ${(d.seamlessStatus['windows'] as List?)?.length ?? 0}',
  ].join(' · ');
  Obj _snapshot() => {
    if (toolSummary.isNotEmpty) 'tool_activity': toolSummary,
    'sid': d.sid,
    'generation': 1,
    'peer_name': d.visitorName,
    'path': d.path['badge'] as String? ?? '',
    'ready': d.ready,
    'started_at_ms': d.inboundStarted?.millisecondsSinceEpoch ?? 0,
    'mic_level': ((d.micStatus['level'] as num? ?? 0).clamp(0, 1) * 10).round(),
    'controls': {
      for (final name in _labels.keys)
        if (name != 'mic' || d.sessionExtensions.contains('avinput'))
          name: _control(name),
    },
  };

  Future<Obj> _nativeAction(MethodCall call) async {
    if (call.method != 'action' || call.arguments is! Map) {
      return {'ok': false, 'error': '无效操作'};
    }
    final p = call.arguments as Map;
    if (!mounted ||
        !d.hasInbound ||
        d.sid != p['sid'] ||
        p['generation'] != 1) {
      return {'ok': false, 'error': '本次共享已结束'};
    }
    final name = p['action'];
    if (name is! String ||
        (name != 'disconnect' &&
            (p['enabled'] is! bool || !_labels.containsKey(name)))) {
      return {'ok': false, 'error': '无效操作'};
    }
    try {
      await _apply(p['sid'] as String, name, p['enabled'] as bool? ?? false);
      return {
        'ok': true,
        if (mounted && d.hasInbound && d.sid == p['sid']) 'state': _snapshot(),
      };
    } catch (e) {
      return {
        'ok': false,
        'error': userActionError(e),
        if (mounted && d.hasInbound && d.sid == p['sid']) 'state': _snapshot(),
      };
    }
  }

  Future<void> _apply(String id, String name, bool enabled) async {
    if (!d.hasInbound || d.sid != id) throw const RpcFailure('CLOSED', '共享已结束');
    if (name == 'disconnect') {
      await d.disconnect();
      return;
    }
    if (_control(name)['available'] != true) {
      throw const RpcFailure('FORBIDDEN', '本次共享未开放此操作');
    }
    switch (name) {
      case 'mic':
        await d.active('mic.set', {'enabled': enabled});
      case 'input' || 'clipboard' || 'file':
        await d.setSessionGrant(name, enabled);
      case 'privacy':
        await d.toggleHost('privacy.set', enabled);
      case 'mute':
        await d.toggleHost('mute.set', enabled);
      case 'input_lock':
        await d.setInputLock(enabled);
    }
  }

  Future<void> _toggle(String id, String name, bool enabled) async {
    if (name == 'input_lock' && enabled) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('临时锁定本机键鼠？'),
          content: const Text('15 秒后自动恢复。Ctrl+Alt+Del 可提前解除 Windows 输入锁。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('锁定 15 秒'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _apply(id, name, enabled);
  }

  Future<void> _tools(String which) async {
    final id = menuSession;
    menuSession = null;
    if (id == null || id != d.sid || !d.ready || !d.hasInbound) return;
    switch (which) {
      case 'expand':
        if (shown != id) return;
        bool expanded;
        try {
          expanded =
              await _channel.invokeMethod<bool>('expand', {
                'sid': id,
                'generation': 1,
              }) ==
              true;
        } on PlatformException {
          expanded = false;
        } on MissingPluginException {
          expanded = false;
        }
        if (!expanded && mounted && d.sid == id) {
          message(
            context,
            '浮窗暂时无法展开，可在共享工具中查看本场访问权限。',
            kind: NoticeKind.warning,
          );
        }
      case 'terminal' || 'seamless':
        await openDesktopTool(context, d, which);
      case 'mic':
        await showSessionTool(
          context,
          d,
          '麦克风接收',
          (_) => SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: MicControls(d),
          ),
        );
      case 'permissions':
        setState(() => collapsed = !collapsed);
      case 'display':
        await showHostDisplays(context, d);
      case 'files':
        widget.onFiles();
      case 'clipboard':
        await showDialog<void>(
          context: context,
          builder: (_) => _HostClipboard(d, id),
        );
    }
  }

  Widget _toolsButton() => PopupMenuButton<String>(
    key: const Key('incoming-tools'),
    tooltip: '共享工具',
    onOpened: () => menuSession = d.sid,
    onSelected: _tools,
    icon: const Icon(Icons.tune_rounded, size: 18),
    itemBuilder: (_) => [
      if (shown == d.sid)
        const PopupMenuItem(
          key: Key('incoming-native-expand'),
          value: 'expand',
          child: Text('展开屏幕角落的来访浮窗'),
        ),
      if (shown == d.sid)
        PopupMenuItem(
          key: const Key('incoming-local-permissions'),
          value: 'permissions',
          child: Text(collapsed ? '展开本场访问权限' : '收起本场访问权限'),
        ),
      if (d.sessionExtensions.contains('avinput'))
        const PopupMenuItem(value: 'mic', child: Text('麦克风接收设置')),
      for (final tool in ['seamless', 'terminal'])
        if (d.scopes.contains(tool) &&
            d.sessionExtensions.contains(extensionFor(tool)))
          PopupMenuItem(
            value: tool,
            child: Text(tool == 'seamless' ? '选择共享应用与窗口' : '远程终端状态'),
          ),
      const PopupMenuItem(value: 'display', child: Text('显示与画质')),
      PopupMenuItem(
        value: 'clipboard',
        enabled: d.canSend('clipboard') || d.canReceive('clipboard'),
        child: const Text('共享剪贴板'),
      ),
      PopupMenuItem(
        value: 'files',
        enabled:
            d.canSend('file') || d.canReceive('file') || d.transfers.isNotEmpty,
        child: const Text('打开传输中心'),
      ),
    ],
  );
  String get elapsed {
    final start = d.inboundStarted;
    if (start == null || !d.ready) return '正在连接';
    final seconds = DateTime.now()
        .difference(start)
        .inSeconds
        .clamp(0, 3599999);
    String two(int v) => v.toString().padLeft(2, '0');
    return seconds >= 3600
        ? '${seconds ~/ 3600}:${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}'
        : '${two(seconds ~/ 60)}:${two(seconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final id = d.sid;
    final native = shown == id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: widget.child),
        if (d.hasInbound && id != null)
          Material(
            color: panel,
            child: SafeArea(
              top: false,
              child: Container(
                key: const Key('incoming-panel'),
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: line)),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.screen_share_outlined,
                          color: primary,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${d.visitorName} · ${d.ready ? '正在访问本机' : '正在连接'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        if (!native) ...[
                          if (d.path['badge'] case final String path)
                            ChipLabel(path, color: pathColor(path)),
                          const SizedBox(width: 6),
                          Text(elapsed, style: mono),
                          IconButton(
                            key: const Key('incoming-expand'),
                            tooltip: collapsed ? '展开共享权限' : '折叠共享权限',
                            onPressed: () =>
                                setState(() => collapsed = !collapsed),
                            icon: Icon(
                              collapsed ? Icons.expand_less : Icons.expand_more,
                              size: 19,
                            ),
                          ),
                        ],
                        if (d.ready) _toolsButton(),
                        TextButton.icon(
                          key: const Key('incoming-disconnect'),
                          onPressed: () => action(
                            context,
                            () => _apply(id, 'disconnect', false),
                          ),
                          icon: const Icon(
                            Icons.call_end,
                            size: 15,
                            color: danger,
                          ),
                          label: const Text(
                            '断开',
                            style: TextStyle(color: danger),
                          ),
                        ),
                      ],
                    ),
                    if (toolSummary.isNotEmpty && !collapsed)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            toolSummary,
                            style: const TextStyle(color: muted, fontSize: 12),
                          ),
                        ),
                      ),
                    if (!collapsed)
                      Wrap(
                        spacing: 5,
                        runSpacing: 3,
                        children: [
                          for (final entry in _labels.entries)
                            FilterChip(
                              key: ValueKey('inbound-${entry.key}'),
                              label: Text(entry.value),
                              selected: _control(entry.key)['enabled']!,
                              onSelected: _control(entry.key)['available']!
                                  ? (v) => action(
                                      context,
                                      () => _toggle(id, entry.key, v),
                                    )
                                  : null,
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _HostClipboard extends StatefulWidget {
  const _HostClipboard(this.d, this.sid);
  final DeskController d;
  final String sid;
  @override
  State<_HostClipboard> createState() => _HostClipboardState();
}

class _HostClipboardState extends State<_HostClipboard> {
  final editor = TextEditingController();
  @override
  void dispose() {
    editor.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.d,
    builder: (ctx, _) {
      final d = widget.d, live = d.sid == widget.sid && d.hasInbound && d.ready;
      return AlertDialog(
        scrollable: true,
        title: const Text('共享剪贴板'),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('同步系统剪贴板'),
                value: live && d.clipboardSync,
                onChanged:
                    live &&
                        (d.canSend('clipboard') || d.canReceive('clipboard'))
                    ? (v) {
                        d.clipboardSync = v;
                        d.changed();
                      }
                    : null,
              ),
              TextField(
                controller: editor,
                maxLength: 2048,
                maxLines: 3,
                decoration: const InputDecoration(hintText: '输入发送给对方的文本'),
              ),
              for (final c in (live ? d.clips : <Obj>[]).take(5))
                ListTile(
                  dense: true,
                  title: Text(
                    c['text'] as String,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(c['inbound'] == true ? '已接收' : '已发送'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
          FilledButton(
            onPressed: live && d.canSend('clipboard')
                ? () => action(ctx, () => d.clipboard(editor.text))
                : null,
            child: const Text('发送文本'),
          ),
        ],
      );
    },
  );
}
