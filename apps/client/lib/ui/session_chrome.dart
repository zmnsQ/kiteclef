import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'flat_art.dart' show KiteMark;

/// Only the launcher and an explicitly opened menu own pointer input. The
/// status projection is composited over the video without changing its bounds.
class SessionChrome extends StatefulWidget {
  const SessionChrome({
    super.key,
    required this.showStatus,
    required this.menuOpen,
    required this.onToggleMenu,
    required this.status,
    required this.menu,
  });

  final bool showStatus;
  final bool menuOpen;
  final VoidCallback onToggleMenu;
  final Widget status;
  final Widget menu;

  @override
  State<SessionChrome> createState() => _SessionChromeState();
}

class _SessionChromeState extends State<SessionChrome> {
  static const _size = 44.0;
  static const _margin = 8.0;
  Offset? _fraction;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final width = box.maxWidth;
      final height = box.maxHeight;
      final travelX = math.max(0.0, width - _size - _margin * 2);
      final topInset = math.min(44.0, math.max(0.0, height - _size - _margin));
      final travelY = math.max(0.0, height - topInset - _size - _margin);
      final dx = _margin + travelX * (_fraction?.dx ?? 1);
      final dy =
          topInset +
          (_fraction == null
              ? math.min(18.0, travelY)
              : travelY * _fraction!.dy);
      const gap = 7.0;
      final panelWidth = math.min(372.0, math.max(0.0, width - _margin * 2));
      final below = math.max(0.0, height - dy - _size - gap - _margin);
      final above = math.max(0.0, dy - gap - topInset);
      final openBelow = below >= 128 || below >= above;
      final panelLeft = (dx + _size - panelWidth)
          .clamp(_margin, math.max(_margin, width - panelWidth - _margin))
          .toDouble();
      return Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          if (widget.showStatus)
            Positioned(
              top: 8,
              left: _margin,
              right: _margin,
              child: IgnorePointer(
                key: const Key('session-passive-status'),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: widget.status,
                ),
              ),
            ),
          if (widget.menuOpen)
            Positioned(
              left: panelLeft,
              top: openBelow ? dy + _size + gap : null,
              bottom: openBelow ? null : height - dy + gap,
              width: panelWidth,
              child: Material(
                key: const Key('session-floating-menu'),
                elevation: 7,
                color: const Color(0xfff8f9fc),
                borderRadius: BorderRadius.circular(14),
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: openBelow ? below : above,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(8),
                    child: widget.menu,
                  ),
                ),
              ),
            ),
          if (width >= _size && height >= _size)
            Positioned(
              left: dx,
              top: dy,
              width: _size,
              height: _size,
              child: GestureDetector(
                key: const Key('session-floating-launcher'),
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (event) {
                  setState(() {
                    final currentX = travelX * (_fraction?.dx ?? 1);
                    final currentY = _fraction == null
                        ? math.min(18.0, travelY)
                        : travelY * _fraction!.dy;
                    _fraction = Offset(
                      travelX == 0
                          ? 0
                          : ((currentX + event.delta.dx) / travelX)
                                .clamp(0.0, 1.0)
                                .toDouble(),
                      travelY == 0
                          ? 0
                          : ((currentY + event.delta.dy) / travelY)
                                .clamp(0.0, 1.0)
                                .toDouble(),
                    );
                  });
                },
                child: Material(
                  elevation: 5,
                  color: const Color(0xe8242d3d),
                  shape: const CircleBorder(),
                  child: IconButton(
                    key: const Key('session-open-controls'),
                    tooltip: widget.menuOpen ? '收起会话工具' : '会话工具（可拖动）',
                    isSelected: widget.menuOpen,
                    onPressed: widget.onToggleMenu,
                    icon: const KiteMark(size: 30),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}
