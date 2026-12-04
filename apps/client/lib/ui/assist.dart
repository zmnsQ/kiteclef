import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart';
import '../state/desk_controller.dart';
import 'design.dart';
import 'assistance_state.dart';
import 'devices.dart';
import 'local_role.dart';
import 'login.dart';

class AssistPage extends StatefulWidget {
  const AssistPage(this.d, {super.key});
  final DeskController d;
  @override
  State<AssistPage> createState() => _AssistState();
}

class _AssistState extends State<AssistPage> {
  final input = TextEditingController(), focus = FocusNode();
  AssistanceState get assistance => AssistanceState.of(widget.d);
  String? error;
  Timer? timer;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    focus.addListener(_refresh);
    assistance.addListener(_onSharedChange);
    if (assistance.live) _countdown();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _onSharedChange() {
    if (assistance.live && timer?.isActive != true) _countdown();
    if (!assistance.live) timer?.cancel();
    _refresh();
  }

  @override
  void didUpdateWidget(AssistPage old) {
    super.didUpdateWidget(old);
    if (old.d != widget.d) {
      AssistanceState.of(old.d).removeListener(_onSharedChange);
      assistance.addListener(_onSharedChange);
      timer?.cancel();
      if (assistance.live) _countdown();
    }
  }

  void _countdown() {
    timer?.cancel();
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!assistance.live) t.cancel();
      _refresh();
    });
  }

  @override
  void dispose() {
    assistance.removeListener(_onSharedChange);
    timer?.cancel();
    input.dispose();
    focus.dispose();
    super.dispose();
  }

  Future<void> issue({bool replace = false}) async {
    if (busy || widget.d.guestReconnecting) return;
    if (!widget.d.authenticated) {
      await widget.d.startGuest();
      if (!mounted) return;
      if (!widget.d.authenticated) {
        setState(() => error = '协助服务未连接，请检查连接设置。');
        return;
      }
    }
    if (!widget.d.allowIncoming && !await selectRole(context, widget.d, true)) {
      return;
    }
    if (!mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await assistance.issue(replace: replace);
    } catch (e) {
      if (mounted && !(e is RpcFailure && e.code == 'EXPIRED')) {
        setState(
          () => error = e is RpcFailure && e.code == 'RATE_LIMITED'
              ? '生成过于频繁，请稍后重试。'
              : '未能生成协助码，请稍后重试。',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> join() async {
    if (busy || input.text.length != 8) return;
    final d = widget.d,
        navigator = Navigator.of(context, rootNavigator: true),
        digits = input.text;
    if (!d.signedIn && (!await showAccountLogin(context, d) || !mounted)) {
      return;
    }
    if (d.sid != null || d.invite != null || busy || input.text != digits) {
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final r = await d.call('assist.redeem', {'code': digits});
      if (navigator.mounted && d.authenticated) {
        await showPair(
          navigator.context,
          d,
          Obj.from(r['device']),
          assistance: r,
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is RpcFailure && e.code == 'UNAUTHENTICATED'
              ? '协助码无效，请与对方核对后重新输入。'
              : connectionMessage(e),
        );
      } else if (navigator.mounted) {
        message(
          navigator.context,
          connectionMessage(e),
          kind: NoticeKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> editScopes() async {
    final selected = {...assistance.scopes};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text(assistance.live ? '更新协助权限与协助码' : '协助权限'),
          content: SizedBox(
            width: 360,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final s in assistance.availableScopes)
                  FilterChip(
                    label: Text(scopeNames[s]!),
                    selected: selected.contains(s),
                    onSelected: s == 'view'
                        ? null
                        : (v) => update(() {
                            if (v) {
                              selected.add(s);
                            } else {
                              selected.remove(s);
                            }
                          }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        busy = true;
        error = null;
      });
      try {
        await assistance.updateScopes(selected);
      } catch (_) {
        if (mounted) setState(() => error = '权限更新失败，原协助码的访问范围仍然有效。');
      } finally {
        if (mounted) setState(() => busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.d, shared = assistance;
    final live = shared.live, seconds = shared.seconds;
    final host = d.config.host && !d.config.bidirectional;
    final digits = live ? shared.code! : '••••••••';
    final receive = _AssistSection(
      icon: Icons.screen_share_outlined,
      title: '允许他人协助本机',
      note: '将协助码告诉对方，收到请求后点允许。',
      trailing: IconButton(
        tooltip: '设置协助权限',
        icon: const Icon(Icons.tune_rounded, size: 17),
        onPressed: busy || d.guestReconnecting ? null : editScopes,
      ),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            label: live ? '本机协助码' : '尚未生成协助码',
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: digits.substring(0, 3)),
                    TextSpan(
                      text: digits[3],
                      style: const TextStyle(letterSpacing: 13),
                    ),
                    TextSpan(text: digits.substring(4)),
                  ],
                ),
                key: const Key('issued-code'),
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 32,
                  letterSpacing: 2,
                  color: live ? ink : faint,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  value: live ? seconds / 300 : 0,
                  strokeWidth: 2,
                  backgroundColor: line,
                  color: primary,
                ),
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  d.guestReconnecting
                      ? '协助服务正在重连…'
                      : live
                      ? '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')} 后失效'
                      : shared.code == null
                      ? '5 分钟有效'
                      : '协助码已过期',
                  style: const TextStyle(fontSize: 12, color: muted),
                ),
              ),
              if (live)
                SizedBox(
                  width: 30,
                  height: 25,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    tooltip: '生成新的协助码',
                    onPressed: busy ? null : () => issue(replace: true),
                    icon: const Icon(Icons.refresh_rounded, size: 15),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 19),
          FilledButton.icon(
            key: host
                ? const Key('assist-submit')
                : const Key('assist-generate'),
            onPressed: busy || d.guestReconnecting
                ? null
                : live
                ? () async {
                    try {
                      await shared.copy();
                      if (context.mounted) {
                        message(context, '协助码已复制', kind: NoticeKind.success);
                      }
                    } catch (e) {
                      if (mounted) setState(() => error = connectionMessage(e));
                    }
                  }
                : issue,
            icon: Icon(
              live ? Icons.copy_outlined : Icons.key_rounded,
              size: 15,
            ),
            label: Text(
              live
                  ? '复制协助码'
                  : d.allowIncoming
                  ? '生成协助码'
                  : '允许本机协助',
            ),
          ),
        ],
      ),
    );
    final offer = _AssistSection(
      icon: Icons.devices_rounded,
      title: '远程协助他人',
      note: '输入对方提供的 8 位协助码。',
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: 45,
            child: Stack(
              fit: StackFit.expand,
              children: [
                TextField(
                  key: const Key('assist-digits'),
                  controller: input,
                  focusNode: focus,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.go,
                  style: const TextStyle(color: Colors.transparent),
                  showCursor: false,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(8),
                  ],
                  onSubmitted: (_) => join(),
                  onChanged: (_) => _refresh(),
                  decoration: InputDecoration(
                    label: Semantics(
                      label: '8 位协助码',
                      child: const SizedBox.shrink(),
                    ),
                    border: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    filled: false,
                  ),
                ),
                ExcludeSemantics(
                  child: IgnorePointer(
                    child: Row(
                      children: [
                        for (var i = 0; i < 8; i++) ...[
                          if (i > 0) SizedBox(width: i == 4 ? 8 : 3),
                          Expanded(
                            child: Container(
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color:
                                      focus.hasFocus && i == input.text.length
                                      ? primary
                                      : line,
                                ),
                                borderRadius: BorderRadius.circular(6),
                                color: bg,
                              ),
                              child: Text(
                                i < input.text.length ? input.text[i] : '',
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            input.text.isEmpty ? '支持粘贴完整协助码' : '已输入 ${input.text.length} / 8 位',
            style: const TextStyle(color: muted, fontSize: 12),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: host
                ? const Key('assist-connect')
                : const Key('assist-submit'),
            onPressed: busy
                ? null
                : !d.signedIn && input.text.length != 8
                ? () => showAccountLogin(context, d)
                : input.text.length == 8
                ? join
                : null,
            icon: const Icon(Icons.arrow_forward_rounded, size: 15),
            label: const Text('发起协助'),
          ),
        ],
      ),
    );
    return ColoredBox(
      color: bg,
      child: LayoutBuilder(
        builder: (ctx, b) {
          final pad = b.maxWidth < 480 ? 16.0 : 28.0;
          final room = b.maxWidth - 2 * pad;
          return ListView(
            padding: EdgeInsets.fromLTRB(pad, 27, pad, 32),
            children: [
              const PageTitle('远程协助'),
              const SizedBox(height: 22),
              if (room >= 570)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: receive),
                    const SizedBox(width: 14),
                    Expanded(child: offer),
                  ],
                )
              else ...[
                receive,
                const SizedBox(height: 14),
                offer,
              ],
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(error!, style: const TextStyle(color: danger)),
                ),
              const SizedBox(height: 26),
              const Text(
                '最近协助',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 9),
              if (shared.recent.isEmpty)
                const Surface(
                  Row(
                    children: [
                      StudioGraphic(
                        'assist_empty',
                        size: 86,
                        fallback: Icons.history_rounded,
                      ),
                      SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          '本次登录还没有协助记录。协助朋友时，请先向对方获取协助码。',
                          style: TextStyle(color: muted, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                )
              else
                Surface(
                  Column(
                    children: [
                      for (final record in shared.recent)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            children: [
                              Icon(
                                record.incoming
                                    ? Icons.call_received_rounded
                                    : Icons.call_made_rounded,
                                size: 16,
                                color: primary,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  record.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text(
                                record.incoming ? '已允许访问' : '已发起协助',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: muted,
                                ),
                              ),
                              const SizedBox(width: 9),
                              Text(
                                '${record.time.hour.toString().padLeft(2, '0')}:${record.time.minute.toString().padLeft(2, '0')}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _AssistSection extends StatelessWidget {
  const _AssistSection({
    required this.icon,
    required this.title,
    required this.note,
    required this.content,
    this.trailing,
  });
  final IconData icon;
  final String title, note;
  final Widget content;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => Surface(
    Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: selectedSurface,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: primary, size: 21),
            ),
            const Spacer(),
            if (trailing != null) SizedBox(height: 40, child: trailing),
          ],
        ),
        const SizedBox(height: 14),
        Text(
          title,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            letterSpacing: -.35,
          ),
        ),
        const SizedBox(height: 4),
        Text(note, style: const TextStyle(fontSize: 12, color: muted)),
        const SizedBox(height: 20),
        content,
      ],
    ),
    padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
  );
}
