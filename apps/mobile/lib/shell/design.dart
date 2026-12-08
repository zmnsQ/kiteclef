import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';

import 'android_glass.dart';
import 'flat_art.dart' show FlatCover, FlatIllustration, KiteMark;

/// Kiteclef "Modern Airy Flat" tokens, shared with the desktop client.
const ink = Color(0xff0f172a),
    muted = Color(0xff475467),
    accent = Color(0xffd63f2a),
    accentInk = Color(0xffc2351f),
    paper = Color(0xfff7f8fa),
    hairline = Color(0xffe4e7ec),
    success = Color(0xff067647);
final theme = ThemeData(
  colorScheme: ColorScheme.fromSeed(seedColor: accent).copyWith(
    primary: accent,
    onPrimary: Colors.white,
    surface: Colors.white,
    onSurface: ink,
    onSurfaceVariant: muted,
    surfaceTint: Colors.transparent,
    outline: hairline,
    outlineVariant: hairline,
    secondaryContainer: const Color(0xfffdefeb),
    onSecondaryContainer: accentInk,
  ),
  scaffoldBackgroundColor: paper,
  dividerColor: hairline,
  appBarTheme: const AppBarTheme(
    backgroundColor: paper,
    surfaceTintColor: Colors.transparent,
    foregroundColor: ink,
    elevation: 0,
    scrolledUnderElevation: 0,
  ),
  inputDecorationTheme: InputDecorationTheme(
    filled: true,
    fillColor: Colors.white,
    hintStyle: const TextStyle(color: Color(0xff667085)),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: hairline),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: hairline),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: const BorderSide(color: accent, width: 1.4),
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      minimumSize: const Size(48, 48),
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      foregroundColor: ink,
      side: const BorderSide(color: hairline),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  ),
  navigationBarTheme: NavigationBarThemeData(
    backgroundColor: Colors.white,
    surfaceTintColor: Colors.transparent,
    indicatorColor: const Color(0xfffdefeb),
    elevation: 0,
  ),
  snackBarTheme: SnackBarThemeData(
    behavior: SnackBarBehavior.floating,
    backgroundColor: ink,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
  ),
);
String platformName(Object? key) =>
    const {
      'macos': 'macOS',
      'windows': 'Windows',
      'linux': 'Linux',
      'ios': 'iOS',
      'android': 'Android',
    }[key] ??
    '设备';

class Panel extends StatelessWidget {
  const Panel(this.child, {super.key, this.padding = const EdgeInsets.all(18)});
  final Widget child;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => Container(
    padding: padding,
    decoration: androidGlassEnabled
        ? null
        : BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: hairline),
          ),
    child: Material(type: MaterialType.transparency, child: child),
  );
}

class Glyph extends StatelessWidget {
  const Glyph(this.icon, {super.key, this.color = accent, this.size = 42});
  final IconData icon;
  final Color color;
  final double size;
  @override
  Widget build(BuildContext context) => androidGlassEnabled
      ? SizedBox.square(
          dimension: size,
          child: Icon(icon, color: glassMuted, size: size * .52),
        )
      : Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: color.withValues(alpha: .1),
            borderRadius: BorderRadius.circular(size * .32),
          ),
          child: Icon(icon, color: color, size: size * .50),
        );
}

class StatusPill extends StatelessWidget {
  const StatusPill(this.text, {super.key, this.online = false});
  final String text;
  final bool online;
  @override
  Widget build(BuildContext context) => androidGlassEnabled
      ? Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              online ? Icons.check_circle_outline : Icons.remove_circle_outline,
              size: 15,
              color: glassMuted,
            ),
            const SizedBox(width: 5),
            Text(text, style: const TextStyle(color: glassMuted, fontSize: 12)),
          ],
        )
      : Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: online ? const Color(0xffecfdf3) : Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: online ? const Color(0xffabefc6) : hairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TweenAnimationBuilder<double>(
                key: ValueKey(online),
                tween: Tween(begin: 0, end: 1),
                duration: online && !MediaQuery.disableAnimationsOf(context)
                    ? const Duration(milliseconds: 2600)
                    : Duration.zero,
                builder: (_, progress, _) {
                  final glow = math
                      .pow(math.sin(2 * math.pi * progress), 2)
                      .toDouble();
                  return Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: online
                          ? const Color(0xff12a150)
                          : const Color(0xff98a2b3),
                      boxShadow: [
                        if (online)
                          BoxShadow(
                            color: const Color(
                              0xff12a150,
                            ).withValues(alpha: .40 - .22 * glow),
                            blurRadius: 3 + 3 * glow,
                            spreadRadius: 2 * glow,
                          ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(width: 6),
              Text(
                text,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: online ? success : muted,
                ),
              ),
            ],
          ),
        );
}

/// Flat brand art. Historical asset names map onto vector glyphs so callers
/// stay unchanged; nothing here loads raster 3D renders any more.
IconData brandGlyph(String name) => switch (name) {
  'nav_devices' || 'empty_devices_alpha' => Icons.devices_rounded,
  'nav_assist' => Icons.support_agent_rounded,
  'nav_settings' => Icons.tune_rounded,
  'nav_terminal' => Icons.terminal_rounded,
  'nav_transfer' => Icons.drive_file_move_outline,
  'nav_tunnel' => Icons.lan_outlined,
  'nav_gaming' => Icons.sports_esports_outlined,
  'nav_peripherals' => Icons.usb_rounded,
  'badge_security' => Icons.verified_user_outlined,
  _ => Icons.widgets_outlined,
};

class BrandArtwork extends StatelessWidget {
  const BrandArtwork(this.name, {super.key, required this.size});
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (name == 'kiteclef_logo_mark_alpha') return KiteMark(size: size);
    if (androidGlassEnabled) {
      return ExcludeSemantics(
        child: SizedBox.square(
          dimension: size,
          child: Icon(brandGlyph(name), color: glassMuted, size: size * .58),
        ),
      );
    }
    if (size >= 72) return FlatIllustration(icon: brandGlyph(name), size: size);
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xfffdefeb),
          borderRadius: BorderRadius.circular(size * .3),
        ),
        child: Icon(brandGlyph(name), color: accent, size: size * .52),
      ),
    );
  }
}

class DeviceCover extends StatelessWidget {
  const DeviceCover({
    super.key,
    this.platform = 'ios',
    required this.child,
    this.art,
    this.height = 148,
  });
  final String platform;
  final String? art;
  final Widget child;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (androidGlassEnabled) {
      return SizedBox(
        width: double.infinity,
        height: art == 'assist'
            ? 136
            : art == null
            ? 85
            : 118,
        child: child,
      );
    }
    final desktop =
        art == null && const {'macos', 'windows', 'linux'}.contains(platform);
    final illustration = switch (art) {
      'empty' => 'empty_devices_alpha',
      'assist' => 'nav_assist',
      'profile' => 'nav_settings',
      _ => 'nav_devices',
    };
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        width: double.infinity,
        height: height,
        child: LayoutBuilder(
          builder: (_, box) => Stack(
            fit: StackFit.expand,
            children: [
              FlatCover(platform: art == null ? platform : null),
              if (!desktop)
                Positioned(
                  right: box.maxWidth * .03,
                  top: 10,
                  bottom: 10,
                  width: box.maxWidth * .36,
                  child: Center(
                    child: FlatIllustration(
                      icon: brandGlyph(illustration),
                      size: (height - 20).clamp(40.0, 150.0).toDouble(),
                    ),
                  ),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  width: box.maxWidth * (desktop ? .86 : .66),
                  height: height,
                  child: child,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget section(String title, {String? detail}) => Padding(
  padding: androidGlassEnabled
      ? const EdgeInsets.fromLTRB(2, 13, 2, 5)
      : const EdgeInsets.fromLTRB(2, 20, 2, 12),
  child: Row(
    children: [
      Expanded(
        child: Text(
          title,
          style: TextStyle(
            fontSize: androidGlassEnabled ? 16 : 19,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
      ),
      if (detail != null)
        Text(detail, style: const TextStyle(fontSize: 12, color: muted)),
    ],
  ),
);
