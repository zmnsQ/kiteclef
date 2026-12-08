import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';

Future<void> showDeviceAccess(
  BuildContext context,
  DeskController d,
  String peer,
  String name,
) async {
  final identity = d.identity;
  final saved = await d.call('account.tools.get', {'peer_id': peer});
  if (!context.mounted || !identical(identity, d.identity)) return;
  final ports = (saved['ports'] as List).whereType<Obj>().toList();
  final apps = (saved['apps'] as List? ?? const [])
      .whereType<String>()
      .toList();
  final savedMode = saved['apps'] == null
      ? 'default'
      : apps.isEmpty
      ? 'none'
      : 'selected';
  var mode = savedMode;
  final removePorts = <int>{}, removeApps = <String>{};
  final hasBackground = saved['background_apps'] is List;
  final oldBackground = (saved['background_apps'] as List? ?? const [])
      .whereType<String>()
      .toSet();
  final background = {...oldBackground};
  final oldBadges = (saved['badge_apps'] as List? ?? const [])
      .whereType<String>()
      .toSet();
  final badges = {...oldBadges};
  Obj? catalog;
  if (hasBackground) {
    try {
      catalog = await d.call('account.tools.apps', {'peer_id': peer});
    } on RpcFailure {
      /* Previously authorized apps may still be revoked below. */
    }
  }
  if (!context.mounted || !identical(identity, d.identity)) return;
  final support = catalog?['background_actions'];
  final available =
      support is Map &&
      support['supported'] == true &&
      support['accessibility'] == true;
  final badgeSupport = catalog?['dock_badges'];
  final badgesAvailable =
      badgeSupport is Map &&
      badgeSupport['supported'] == true &&
      badgeSupport['accessibility'] == true;
  final appNames = {
    for (final item in (catalog?['apps'] as List? ?? const []).whereType<Obj>())
      if (item['identifier'] is String && item['name'] is String)
        item['identifier'] as String: item['name'] as String,
  };
  bool backgroundChanged() =>
      background.length != oldBackground.length ||
      !background.containsAll(oldBackground);

  bool badgesChanged() =>
      badges.length != oldBadges.length || !badges.containsAll(oldBadges);

  await showDialog<void>(
    context: context,
    builder: (ctx) {
      bool saving = false;
      String? error;
      return StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text('$name · 本机授权'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    key: const Key('app-share-mode'),
                    initialValue: savedMode,
                    decoration: const InputDecoration(labelText: '融合桌面允许访问'),
                    items: [
                      const DropdownMenuItem(
                        value: 'default',
                        child: Text('本机可共享的普通窗口'),
                      ),
                      if (apps.isNotEmpty)
                        const DropdownMenuItem(
                          value: 'selected',
                          child: Text('仅已授权应用的窗口'),
                        ),
                      const DropdownMenuItem(
                        value: 'none',
                        child: Text('不共享任何窗口'),
                      ),
                    ],
                    onChanged: saving
                        ? null
                        : (next) => set(() {
                            mode = next ?? mode;
                            removeApps.clear();
                          }),
                  ),
                  const SizedBox(height: 12),
                  const Text('更改后，当前使用相关工具的入站连接将结束。'),
                  if (ports.isEmpty) const ListTile(title: Text('尚无已记住的端口规则')),
                  for (int i = 0; i < ports.length; i++)
                    CheckboxListTile(
                      title: Text(ports[i]['name'] as String),
                      subtitle: Text(
                        '${ports[i]['local_role'] == 'listen' ? '本机监听' : '本机服务'} · 127.0.0.1:${ports[i]['local_port']}',
                      ),
                      value: removePorts.contains(i),
                      onChanged: saving
                          ? null
                          : (value) => set(() {
                              if (value == true) {
                                removePorts.add(i);
                              } else {
                                removePorts.remove(i);
                              }
                            }),
                    ),
                  if (mode == 'selected')
                    for (final id in apps)
                      CheckboxListTile(
                        title: Text(id),
                        subtitle: const Text('允许访问的应用'),
                        value: removeApps.contains(id),
                        onChanged: saving
                            ? null
                            : (value) => set(() {
                                if (value == true) {
                                  removeApps.add(id);
                                } else {
                                  removeApps.remove(id);
                                }
                              }),
                      ),
                  if (hasBackground &&
                      (support is Map && support['supported'] == true ||
                          oldBackground.isNotEmpty)) ...[
                    const Divider(),
                    const ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('允许在后台操作的应用'),
                      subtitle: Text('这台设备可点击已共享窗口的控件，并向选中的文本框输入文字。'),
                    ),
                    if (!available) const Text('请先在本机系统设置中授予辅助功能权限。'),
                    if (appNames.isEmpty && oldBackground.isEmpty)
                      const Text('请先打开需要授权的本机应用。'),
                    for (final id in {...appNames.keys, ...oldBackground})
                      CheckboxListTile(
                        title: Text(appNames[id] ?? id),
                        value: background.contains(id),
                        onChanged:
                            saving ||
                                (!background.contains(id) &&
                                    (!available ||
                                        mode == 'none' ||
                                        mode == 'selected' &&
                                            (!apps.contains(id) ||
                                                removeApps.contains(id))))
                            ? null
                            : (checked) => set(() {
                                if (checked == true) {
                                  background.add(id);
                                } else {
                                  background.remove(id);
                                }
                              }),
                      ),
                  ],
                  if (badgeSupport is Map &&
                          badgeSupport['supported'] == true ||
                      oldBadges.isNotEmpty) ...[
                    const Divider(),
                    const ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('共享应用 Dock 角标'),
                      subtitle: Text('仅显示选中应用的数字，不共享通知内容，也不会开启应用共享。'),
                    ),
                    if (mode != 'selected') const Text('仅“仅已授权应用的窗口”模式下共享角标。'),
                    if (!badgesAvailable) const Text('当前系统不提供角标读取；已保存的设置仍可取消。'),
                    for (final id in {...apps, ...oldBadges})
                      CheckboxListTile(
                        key: ValueKey('dock-badge:$id'),
                        title: Text(appNames[id] ?? id),
                        value: badges.contains(id),
                        onChanged:
                            saving ||
                                (!badges.contains(id) &&
                                    (!badgesAvailable ||
                                        mode != 'selected' ||
                                        !apps.contains(id) ||
                                        removeApps.contains(id)))
                            ? null
                            : (checked) => set(() {
                                if (checked == true) {
                                  badges.add(id);
                                } else {
                                  badges.remove(id);
                                }
                              }),
                      ),
                  ],
                  if (error != null)
                    Text(error!, style: const TextStyle(color: danger)),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
            if (removePorts.isNotEmpty ||
                removeApps.isNotEmpty ||
                mode != savedMode ||
                backgroundChanged() ||
                badgesChanged())
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        if (!identical(d.identity, identity)) {
                          Navigator.pop(ctx);
                          return;
                        }
                        set(() => saving = true);
                        try {
                          // Re-read so revoking a row cannot reinstate previously revoked grants.
                          final latest = await d.call('account.tools.get', {
                            'peer_id': peer,
                          });
                          if (!ctx.mounted ||
                              !identical(d.identity, identity)) {
                            return;
                          }
                          bool removed(Obj port) => removePorts.any(
                            (i) => [
                              'name',
                              'local_role',
                              'local_port',
                            ].every((field) => ports[i][field] == port[field]),
                          );
                          await d.call('account.tools.set', {
                            'peer_id': peer,
                            if (badgesChanged())
                              'badge_apps': {
                                ...(latest['badge_apps'] as List? ?? const [])
                                    .whereType<String>()
                                    .where(
                                      (id) =>
                                          !oldBadges.contains(id) ||
                                          badges.contains(id),
                                    ),
                                ...badges.difference(oldBadges),
                              }.toList(),
                            if (backgroundChanged())
                              'background_apps': {
                                ...(latest['background_apps'] as List? ??
                                        const [])
                                    .whereType<String>()
                                    .where(
                                      (id) =>
                                          !oldBackground.contains(id) ||
                                          background.contains(id),
                                    ),
                                ...background.difference(oldBackground),
                              }.toList(),
                            if (removePorts.isNotEmpty)
                              'ports': (latest['ports'] as List)
                                  .whereType<Obj>()
                                  .where((p) => !removed(p))
                                  .toList(),
                            if (mode != savedMode)
                              'apps': switch (mode) {
                                'default' => null,
                                'none' => <String>[],
                                _ =>
                                  apps
                                      .where((a) => !removeApps.contains(a))
                                      .toList(),
                              }
                            else if (removeApps.isNotEmpty &&
                                latest['apps'] is List)
                              'apps': (latest['apps'] as List)
                                  .whereType<String>()
                                  .where((a) => !removeApps.contains(a))
                                  .toList(),
                          });
                          if (ctx.mounted) Navigator.pop(ctx);
                        } catch (e) {
                          if (ctx.mounted) {
                            set(() {
                              saving = false;
                              error = userActionError(e);
                            });
                          }
                        }
                      },
                child: Text(
                  mode == savedMode && !backgroundChanged() && !badgesChanged()
                      ? '撤销所选授权'
                      : '保存共享设置',
                ),
              ),
          ],
        ),
      );
    },
  );
}
