import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Android's native Flutter adaptation of the Liquid Glass UI visual system.
/// No WebView, extra GPU surfaces, or continuous shader loops are needed.
bool get androidGlassEnabled =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Widget androidGlassBackdrop(Widget child) =>
    androidGlassEnabled ? AndroidGlassBackdrop(child: child) : child;

const glassInk = Color(0xff191b20);
const glassMuted = Color(0xff565961);
const glassAccent = Color(0xffbd382c);
const glassPaper = Color(0xfff7f7f6);

ThemeData androidGlassTheme(ThemeData base) => base.copyWith(
  colorScheme: base.colorScheme.copyWith(
    primary: glassAccent,
    onPrimary: Colors.white,
    surface: glassPaper,
    onSurface: glassInk,
    onSurfaceVariant: glassMuted,
    surfaceTint: Colors.transparent,
    secondaryContainer: const Color(0xfffce6df),
    onSecondaryContainer: const Color(0xff7c281c),
    outline: const Color(0xffc6c7cb),
    outlineVariant: const Color(0xffdddddf),
  ),
  scaffoldBackgroundColor: glassPaper,
  appBarTheme: base.appBarTheme.copyWith(
    backgroundColor: glassPaper,
    foregroundColor: glassInk,
  ),
  bottomSheetTheme: const BottomSheetThemeData(
    backgroundColor: Color(0xfffafaf9),
    modalBackgroundColor: Color(0xfffafaf9),
    surfaceTintColor: Colors.transparent,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(30)),
    ),
  ),
  dialogTheme: DialogThemeData(
    backgroundColor: const Color(0xfffafaf9),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(27)),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      minimumSize: const Size(48, 48),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      elevation: 0,
    ),
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      foregroundColor: glassInk,
      minimumSize: const Size(48, 48),
      side: const BorderSide(color: Color(0xffbfc1c5)),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  ),
  inputDecorationTheme: base.inputDecorationTheme.copyWith(
    filled: true,
    fillColor: const Color(0xffffffff),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: Color(0xffd0d1d4)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: glassAccent, width: 1.5),
    ),
  ),
  switchTheme: SwitchThemeData(
    trackColor: WidgetStateProperty.resolveWith((states) {
      if (states.contains(WidgetState.disabled)) return const Color(0xffe8e8e9);
      if (states.contains(WidgetState.selected)) return const Color(0xffc34537);
      return const Color(0xffdedfe1);
    }),
    thumbColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? const Color(0xffa5a6ab)
          : Colors.white,
    ),
  ),
);

class AndroidGlassBackdrop extends StatelessWidget {
  const AndroidGlassBackdrop({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      ColoredBox(color: glassPaper, child: child);
}

/// The small glass surfaces use a directional edge highlight. Blur is opt-in
/// and confined to a clipped navigation surface; live video never uses it.
class AndroidGlassSurface extends StatelessWidget {
  const AndroidGlassSurface({
    super.key,
    required this.child,
    this.radius = 24,
    this.dark = false,
    this.lens = false,
    this.blur = false,
  });

  final Widget child;
  final double radius;
  final bool dark, lens, blur;

  @override
  Widget build(BuildContext context) {
    final border = BorderRadius.circular(radius);
    final surface = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: border,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dark
              ? const [Color(0xf7526277), Color(0xf0263046), Color(0xf0202536)]
              : lens
              ? const [Color(0xfcffffff), Color(0xe9f8faff), Color(0xe5e1e7fc)]
              : const [Color(0xf5ffffff), Color(0xe8edf0fe), Color(0xdce9edf9)],
          stops: const [0, .48, 1],
        ),
        border: Border.all(
          color: dark ? const Color(0x999baacb) : const Color(0xf0ffffff),
          width: 1,
        ),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(painter: _LensRim(dark: dark)),
            ),
          ),
          child,
        ],
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: border,
        boxShadow: [
          BoxShadow(
            color: dark ? const Color(0x580a1121) : const Color(0x26393974),
            offset: Offset(0, lens ? 3 : 6),
            blurRadius: lens ? 8 : 18,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: border,
        child: blur
            ? BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                child: surface,
              )
            : surface,
      ),
    );
  }
}

class _LensRim extends CustomPainter {
  const _LensRim({required this.dark});
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    canvas.drawPath(
      Path()
        ..moveTo(w * .06, h * .22)
        ..quadraticBezierTo(w * .22, h * .01, w * .53, h * .055)
        ..quadraticBezierTo(w * .78, h * .08, w * .93, h * .2),
      Paint()
        ..shader = LinearGradient(
          colors: [
            Colors.white.withValues(alpha: 0),
            Colors.white.withValues(alpha: dark ? .68 : .94),
            Colors.white.withValues(alpha: 0),
          ],
        ).createShader(Offset.zero & size)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.15,
    );
  }

  @override
  bool shouldRepaint(covariant _LensRim oldDelegate) =>
      oldDelegate.dark != dark;
}

/// Flat tabs with one underline and a full-height tap target for each item.
class AndroidGlassTabs extends StatelessWidget {
  const AndroidGlassTabs({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelected,
    this.icons,
  }) : assert(labels.length >= 2),
       assert(icons == null || icons.length == labels.length);

  final List<String> labels;
  final List<IconData>? icons;
  final int selected;
  final ValueChanged<int>? onSelected;

  @override
  Widget build(BuildContext context) {
    final navigation = icons != null;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: navigation ? const Color(0xffffffff) : null,
        border: Border(
          top: navigation
              ? const BorderSide(color: Color(0xffdddddf))
              : BorderSide.none,
          bottom: navigation
              ? BorderSide.none
              : const BorderSide(color: Color(0xffdddddf)),
        ),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: Semantics(
                button: true,
                selected: i == selected,
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    onTap: onSelected == null ? null : () => onSelected!(i),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: 48),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 8,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (icons case final symbols?) ...[
                                  Icon(
                                    symbols[i],
                                    size: 18,
                                    color: i == selected
                                        ? glassAccent
                                        : glassMuted,
                                  ),
                                  const SizedBox(height: 3),
                                ],
                                Text(
                                  labels[i],
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: navigation ? 12 : 14,
                                    fontWeight: i == selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: onSelected != null && i == selected
                                        ? glassAccent
                                        : glassMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (i == selected)
                            const Positioned(
                              bottom: 0,
                              left: 10,
                              right: 10,
                              child: SizedBox(
                                key: Key('android-glass-tab-indicator'),
                                height: 2,
                                child: ColoredBox(color: glassAccent),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
