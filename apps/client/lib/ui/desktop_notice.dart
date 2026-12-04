import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../state/desk_notice.dart';

export '../state/desk_notice.dart';

/// Each desktop window owns its own queue. A notification never takes focus.
final _queues = Expando<_NoticeQueue>();

void message(
  BuildContext context,
  String text, {
  NoticeKind kind = NoticeKind.info,
  ({String label, VoidCallback onPressed})? action,
}) {
  final overlay =
      Navigator.maybeOf(context, rootNavigator: true)?.overlay ??
      Overlay.maybeOf(context, rootOverlay: true);
  if (overlay != null) {
    showDeskNotice(overlay, DeskNotice(text, kind: kind), action: action);
  }
}

void showDeskNotice(
  OverlayState overlay,
  DeskNotice notice, {
  ({String label, VoidCallback onPressed})? action,
}) {
  if (!overlay.mounted) return;
  final queue = _queues[overlay] ??= _NoticeQueue(overlay);
  queue.add((notice: notice, action: action));
}

typedef _Item = ({
  DeskNotice notice,
  ({String label, VoidCallback onPressed})? action,
});

class _NoticeQueue {
  _NoticeQueue(this.overlay);
  final OverlayState overlay;
  final items = Queue<_Item>();
  OverlayEntry? entry;
  Key current = UniqueKey();

  void add(_Item item) {
    if (items.isNotEmpty &&
        item.action == null &&
        items.last.action == null &&
        item.notice.kind == items.last.notice.kind &&
        item.notice.text == items.last.notice.text) {
      return;
    }
    items.add(item);
    if (entry != null) return;
    entry = OverlayEntry(
      builder: (_) {
        final first = items.first;
        return _Toast(key: current, item: first, dismiss: dismiss);
      },
    );
    overlay.insert(entry!);
  }

  void dismiss() {
    if (items.isEmpty) return;
    items.removeFirst();
    if (items.isNotEmpty) {
      current = UniqueKey();
      entry!.markNeedsBuild();
    } else {
      entry!.remove();
      entry!.dispose();
      entry = null;
      _queues[overlay] = null;
    }
  }
}

class _Toast extends StatefulWidget {
  const _Toast({super.key, required this.item, required this.dismiss});
  final _Item item;
  final VoidCallback dismiss;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> {
  Timer? timer;
  bool hover = false, focused = false, dismissed = false, accessible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    accessible = MediaQuery.accessibleNavigationOf(context);
    schedule();
  }

  void schedule() {
    timer?.cancel();
    if (dismissed || hover || focused || accessible) return;
    final length = widget.item.notice.text.runes.length;
    final minimum =
        widget.item.notice.kind == NoticeKind.error ||
            widget.item.action != null
        ? 8
        : 5;
    timer = Timer(Duration(seconds: (length ~/ 6).clamp(minimum, 30)), close);
  }

  void close() {
    if (dismissed) return;
    dismissed = true;
    timer?.cancel();
    widget.dismiss();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final notice = widget.item.notice, action = widget.item.action;
    // The overlay is a route's sibling. Put its controls in that window's
    // current focus scope so Tab reaches them without moving focus on arrival.
    final scope = FocusManager.instance.primaryFocus?.nearestScope;
    final scopeContext = scope?.context;
    final sameView =
        scopeContext != null &&
        scopeContext.mounted &&
        View.maybeOf(scopeContext) == View.of(context);
    final (icon, color, tint, label) = switch (notice.kind) {
      NoticeKind.success => (
        Icons.check_circle_outline,
        const Color(0xff067647),
        const Color(0xffecfdf3),
        '成功',
      ),
      NoticeKind.warning => (
        Icons.warning_amber_rounded,
        const Color(0xff934706),
        const Color(0xfffff4df),
        '提醒',
      ),
      NoticeKind.error => (
        Icons.error_outline_rounded,
        const Color(0xffb42318),
        const Color(0xfffef0ee),
        '错误',
      ),
      NoticeKind.access => (
        Icons.verified_user_outlined,
        const Color(0xff6b49a1),
        const Color(0xfff4effc),
        '访问请求',
      ),
      NoticeKind.file => (
        Icons.file_download_outlined,
        const Color(0xff176480),
        const Color(0xffeaf7fa),
        '文件',
      ),
      NoticeKind.info => (
        Icons.info_outline_rounded,
        const Color(0xff315493),
        const Color(0xffedf3ff),
        '提示',
      ),
    };
    return SafeArea(
      minimum: const EdgeInsets.fromLTRB(12, 8, 16, 16),
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Align(
          alignment: Alignment.bottomRight,
          child: LayoutBuilder(
            builder: (context, bounds) {
              return ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 360,
                  maxHeight: bounds.maxHeight * .65,
                ),
                child: MouseRegion(
                  onEnter: (_) {
                    hover = true;
                    schedule();
                  },
                  onExit: (_) {
                    hover = false;
                    schedule();
                  },
                  child: Focus(
                    parentNode: sameView ? scope : null,
                    canRequestFocus: false,
                    onFocusChange: (value) {
                      focused = value;
                      schedule();
                    },
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.escape): close,
                      },
                      child: Material(
                        key: const ValueKey('desktop-notice'),
                        elevation: 6,
                        shadowColor: const Color(0x3d1c2736),
                        color: const Color(0xfffefefe),
                        borderRadius: BorderRadius.circular(14),
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 5, 8),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: tint,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Icon(icon, size: 18, color: color),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: SingleChildScrollView(
                                  primary: false,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Semantics(
                                        container: true,
                                        liveRegion: true,
                                        onDismiss: close,
                                        label: '$label。${notice.text}',
                                        excludeSemantics: true,
                                        child: Text(
                                          notice.text,
                                          style: const TextStyle(
                                            color: Color(0xff1d2939),
                                            fontSize: 13.5,
                                            height: 1.45,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                      if (action != null)
                                        TextButton(
                                          onPressed: () {
                                            close();
                                            action.onPressed();
                                          },
                                          child: Text(action.label),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: '关闭通知',
                                iconSize: 16,
                                visualDensity: VisualDensity.compact,
                                onPressed: close,
                                icon: const Icon(
                                  Icons.close_rounded,
                                  color: Color(0xff667085),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
