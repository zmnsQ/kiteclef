import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import 'design.dart';
import 'terminal.dart' show DesktopToolRpc, toolTitle;

List<Obj> _rows(dynamic list) => list is List
    ? list.whereType<Map>().map((v) => Map<String, dynamic>.from(v)).toList()
    : [];

class SeamlessWorkspace extends StatefulWidget {
  const SeamlessWorkspace({
    super.key,
    required this.sid,
    required this.host,
    required this.mayControl,
    this.mayRemember = false,
    this.editBackgroundAccess,
    required this.events,
    required this.rpc,
    required this.requestPermission,
  });
  final String sid;
  final bool host, mayControl, mayRemember;
  final Future<void> Function(BuildContext)? editBackgroundAccess;
  final DesktopToolRpc rpc;
  final Stream<NodeEvent> events;
  final Future<void> Function(String kind) requestPermission;
  @override
  State<SeamlessWorkspace> createState() => _SeamlessState();
}

class _SeamlessState extends State<SeamlessWorkspace>
    with WidgetsBindingObserver {
  Obj status = {}, inventory = {};
  final windows = <String>{}, apps = <String>{};
  late StreamSubscription<NodeEvent> sub;
  Timer? debounce;
  bool remember = true;
  bool control = false,
      launch = false,
      busy = false,
      reading = false,
      repeat = false,
      dirty = false;
  String? error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    sub = widget.events.listen((e) {
      if (e.method == 'seamless.changed' &&
          e.data['sid'] == widget.sid &&
          e.data['generation'] == 1) {
        debounce?.cancel();
        debounce = Timer(const Duration(milliseconds: 120), () => refresh());
      }
    });
    unawaited(refresh(local: widget.host));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && widget.host && state == AppLifecycleState.resumed) {
      unawaited(refresh(local: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    debounce?.cancel();
    sub.cancel();
    super.dispose();
  }

  Future<void> refresh({bool local = false}) async {
    if (reading) {
      repeat = true;
      return;
    }
    reading = true;
    try {
      final update = await widget.rpc('seamless.status');
      final candidates = local && widget.host
          ? await widget.rpc('seamless.local.list')
          : null;
      if (!mounted) return;
      setState(() {
        status = update;
        if (candidates != null) {
          inventory = candidates;
          if (!dirty) {
            windows
              ..clear()
              ..addAll(
                (candidates['selected_windows'] as List? ?? [])
                    .whereType<String>(),
              );
            apps
              ..clear()
              ..addAll(
                (candidates['selected_apps'] as List? ?? [])
                    .whereType<String>(),
              );
            control = status['control'] == true;
            launch = status['allow_launch'] == true;
          }
        }
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = userActionError(e));
    } finally {
      reading = false;
      if (repeat && mounted) {
        repeat = false;
        unawaited(refresh(local: widget.host));
      }
    }
  }

  Future<void> act(Future<void> Function() cb) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await cb();
      if (mounted) await refresh(local: widget.host);
    } catch (e) {
      if (mounted) setState(() => error = userActionError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> share(bool stop) => act(() async {
    final w = stop ? <String>[] : windows.toList(),
        a = stop ? <String>[] : apps.toList();
    await widget.rpc('seamless.share', {
      'window_ids': w,
      'app_ids': a,
      if (!stop && widget.mayRemember && apps.isNotEmpty && remember)
        'remember': true,
      'control': !stop && control && widget.mayControl,
      'allow_launch': !stop && launch && widget.mayControl,
    });
    if (mounted) {
      setState(() {
        dirty = false;
        if (stop) {
          windows.clear();
          apps.clear();
          control = false;
          launch = false;
        }
      });
    }
  });
  Future<void> permitted(String kind) => act(() async {
    await widget.requestPermission(kind);
  });
  void toggle(Set<String> set, String id, bool value) {
    setState(() {
      dirty = true;
      if (value) {
        set.add(id);
      } else {
        set.remove(id);
      }
    });
  }

  Widget _section(String title, String empty, List<Widget> children) =>
      ProductCard(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TitleText(title, size: 15),
            const Divider(height: 18),
            ...children,
            if (children.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Text(empty, style: const TextStyle(color: muted)),
              ),
          ],
        ),
      );
  List<Widget> hostTools() {
    List<Widget> selectRows(String key, Set<String> selected) => [
      for (final item in _rows(inventory[key]))
        if (item['id'] is String)
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            value: selected.contains(item['id']),
            title: Text(
              toolTitle(
                item[key == 'windows' ? 'title' : 'name'],
                key == 'windows' ? '未命名窗口' : '应用',
              ),
            ),
            subtitle: key == 'windows' && item['app_name'] is String
                ? Text(toolTitle(item['app_name'], '应用'))
                : null,
            onChanged: busy
                ? null
                : (v) => toggle(selected, item['id'], v ?? false),
          ),
    ];
    return [
      if (inventory['screen_permission'] == false)
        ListTile(
          title: const Text('需要屏幕录制权限'),
          trailing: TextButton(
            onPressed: busy ? null : () => permitted('screen'),
            child: const Text('申请录屏权限'),
          ),
        ),
      if (widget.mayControl && inventory['input_permission'] == false)
        ListTile(
          title: const Text('窗口操作需要辅助功能权限'),
          trailing: TextButton(
            onPressed: busy ? null : () => permitted('input'),
            child: const Text('申请辅助功能'),
          ),
        ),
      if (status['background_actions'] case {
        'supported': true,
        'accessibility': final bool ax,
      })
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('后台操作'),
          subtitle: Text(ax ? '仅可操作这台设备已获准访问的应用。' : '本机需要辅助功能权限。'),
          trailing: ax
              ? widget.editBackgroundAccess == null
                    ? null
                    : TextButton(
                        onPressed: busy
                            ? null
                            : () => act(
                                () => widget.editBackgroundAccess!(context),
                              ),
                        child: const Text('管理已授权应用'),
                      )
              : TextButton(
                  onPressed: busy ? null : () => permitted('input'),
                  child: const Text('申请辅助功能'),
                ),
        ),
      _section('共享到对方桌面的窗口', '未找到可共享的窗口', selectRows('windows', windows)),
      const SizedBox(height: 10),
      _section('授权的应用', '暂无可选应用', selectRows('apps', apps)),
      if (widget.mayRemember)
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('为这台设备记住所选应用'),
          subtitle: const Text('下次访问时沿用此选择，单独选中的窗口仅本次共享。'),
          value: remember,
          onChanged: busy ? null : (value) => setState(() => remember = value),
        ),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: const Text('允许操作已选窗口'),
        value: control && widget.mayControl,
        subtitle: !widget.mayControl ? const Text('本次连接已批准查看窗口') : null,
        onChanged:
            busy || !widget.mayControl || inventory['input_permission'] == false
            ? null
            : (v) => setState(() {
                control = v;
                dirty = true;
              }),
      ),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: const Text('允许启动已选应用'),
        value: launch && widget.mayControl,
        onChanged: busy || !widget.mayControl || apps.isEmpty
            ? null
            : (v) => setState(() {
                launch = v;
                dirty = true;
              }),
      ),
      Wrap(
        spacing: 8,
        children: [
          FilledButton(
            key: const Key('seamless-share'),
            onPressed:
                busy ||
                    (windows.isEmpty && apps.isEmpty) ||
                    inventory['screen_permission'] == false
                ? null
                : () => share(false),
            child: const Text('应用共享选择'),
          ),
          if (status['enabled'] == true)
            OutlinedButton(
              onPressed: busy ? null : () => share(true),
              child: const Text('停止窗口共享'),
            ),
        ],
      ),
    ];
  }

  bool backgroundAllowed(String action, Obj window, Obj binding) {
    final capabilities = status['background_actions'];
    if (capabilities is! Map ||
        capabilities['supported'] != true ||
        capabilities['accessibility'] != true) {
      return false;
    }
    if (binding['lease'] is! int ||
        window['window_id'] != binding['window_id']) {
      return false;
    }
    return [window, binding].every(
      (entry) =>
          entry['background_actions'] is List &&
          (entry['background_actions'] as List).contains(action),
    );
  }

  Future<void> operate(String op, Obj window, Obj binding) => act(() async {
    final name = toolTitle(window['title'], '此窗口'),
        params = <String, dynamic>{
          'window_id': window['window_id'],
          'lease': binding['lease'],
        };
    if (op == 'set_text') {
      if (!backgroundAllowed(op, window, binding)) return;
      var value = '';
      final text = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('向“$name”的已选文本框输入'),
          content: TextField(
            autofocus: true,
            maxLines: 4,
            onChanged: (v) => value = v,
            decoration: const InputDecoration(helperText: '请先在独立窗口中点选目标文本框。'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, value),
              child: const Text('发送文字'),
            ),
          ],
        ),
      );
      if (text == null || text.isEmpty || !mounted) return;
      await refresh();
      if (!mounted) return;
      final liveWindow = _rows(status['windows'])
          .where((w) => w['window_id'] == window['window_id'])
          .firstOrNull;
      final liveBinding = _rows(status['attached'])
          .where(
            (b) =>
                b['window_id'] == window['window_id'] &&
                b['lease'] == binding['lease'],
          )
          .firstOrNull;
      if (liveWindow == null ||
          liveBinding == null ||
          !backgroundAllowed(op, liveWindow, liveBinding)) {
        throw const RpcFailure('FORBIDDEN', '本窗口的后台操作授权已结束');
      }
      params['text'] = text;
    } else if (op == 'close') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('关闭对方的“$name”？'),
          content: const Text('可能有尚未保存的内容。仅移除本机视图请选择“移除本机窗口”。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('关闭对方窗口'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    } else if (op == 'move' || op == 'resize') {
      final labels = op == 'move' ? ['X', 'Y'] : ['宽度', '高度'],
          keys = op == 'move' ? ['x', 'y'] : ['w', 'h'];
      final bounds = window['bounds'] as Map? ?? {};
      final values = keys.map((k) => '${bounds[k] ?? ''}').toList();
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(op == 'move' ? '移动窗口' : '调整窗口尺寸'),
          content: SizedBox(
            width: 280,
            child: Row(
              children: [
                for (var i = 0; i < 2; i++)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: TextFormField(
                        initialValue: values[i],
                        keyboardType: TextInputType.number,
                        onChanged: (v) => values[i] = v,
                        decoration: InputDecoration(labelText: labels[i]),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('应用'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      for (var i = 0; i < 2; i++) {
        final n = int.tryParse(values[i]);
        if (n == null || (op == 'resize' && n <= 0)) {
          setState(() => error = '请输入有效的整数尺寸或坐标。');
          return;
        }
        params[keys[i]] = n;
      }
    }
    await widget.rpc('seamless.window.$op', params);
  });
  List<Widget> viewerTools() {
    final attached = {
      for (final entry in _rows(status['attached'])) entry['window_id']: entry,
    };
    return [
      _section('可独立打开的窗口', '等待对方选择共享窗口', [
        for (final w in _rows(status['windows']))
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.filter_none, color: primary),
            title: Text(toolTitle(w['title'], '共享窗口')),
            subtitle: Text(
              [
                toolTitle(w['app_name'], '远程应用'),
                if (attached[w['window_id']] case final binding?)
                  backgroundAllowed('press', w, binding)
                      ? '可在独立窗口中直接点击控件'
                      : status['background_actions']?['supported'] == true
                      ? '仅观看 · 可在被控 Mac 的设备权限中启用本应用的后台操作'
                      : '仅观看',
              ].join(' · '),
            ),
            trailing: attached.containsKey(w['window_id'])
                ? PopupMenuButton<String>(
                    tooltip: '管理独立窗口',
                    enabled: !busy,
                    onSelected: (op) =>
                        operate(op, w, attached[w['window_id']]!),
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'detach',
                        child: Text('移除本机窗口'),
                      ),
                      if (backgroundAllowed(
                        'set_text',
                        w,
                        attached[w['window_id']]!,
                      ))
                        const PopupMenuItem(
                          value: 'set_text',
                          child: Text('向已选文本框输入文字…'),
                        ),
                      if (widget.mayControl && status['control'] == true)
                        for (final item in const {
                          'focus': '聚焦对方窗口',
                          'move': '移动对方窗口',
                          'resize': '调整窗口尺寸',
                          'minimize': '最小化对方窗口',
                          'close': '关闭对方窗口',
                        }.entries)
                          PopupMenuItem(
                            value: item.key,
                            child: Text(item.value),
                          ),
                    ],
                  )
                : OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => act(() async {
                            await widget.rpc('seamless.window.attach', {
                              'window_id': w['window_id'],
                            });
                          }),
                    child: const Text('独立打开'),
                  ),
          ),
      ]),
      if (_rows(status['apps']).isNotEmpty) ...[
        const SizedBox(height: 10),
        _section('授权的应用', '暂无应用', [
          for (final app in _rows(status['apps']))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(toolTitle(app['name'], '应用')),
              leading: const Icon(Icons.apps),
              trailing: TextButton(
                onPressed:
                    busy || !widget.mayControl || status['allow_launch'] != true
                    ? null
                    : () => act(() async {
                        await widget.rpc('seamless.app.launch', {
                          'app_id': app['app_id'],
                        });
                      }),
                child: const Text('启动'),
              ),
            ),
        ]),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              widget.host ? '选择对方可以独立打开的内容' : '已授权窗口将作为本机独立窗口打开',
              style: const TextStyle(color: muted),
            ),
          ),
          IconButton(
            tooltip: '刷新窗口',
            onPressed: busy ? null : () => refresh(local: widget.host),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      if (error != null ||
          (status['reason'] as String? ?? '').trim().isNotEmpty)
        Text(
          error ?? toolTitle(status['reason'], '当前不可用'),
          style: const TextStyle(color: amber),
        ),
      ...widget.host ? hostTools() : viewerTools(),
    ],
  );
}
