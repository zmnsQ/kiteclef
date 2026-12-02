import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';

const ink = Color(0xff27272a),
    muted = Color(0xff6c6565),
    accent = Color(0xffb93f30),
    paper = Color(0xfff7f5f2);
final theme = ThemeData(
  colorScheme: ColorScheme.fromSeed(seedColor: accent).copyWith(
    primary: accent,
    surface: Colors.white,
    onSurface: ink,
    secondaryContainer: const Color(0xfff5dfd9),
    onSecondaryContainer: const Color(0xff662b24),
  ),
  scaffoldBackgroundColor: paper,
  dividerColor: const Color(0xffe8e3e1),
  inputDecorationTheme: InputDecorationTheme(
    filled: true,
    fillColor: const Color(0xfff5f2f0),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide.none,
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      minimumSize: const Size(48, 48),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  ),
  snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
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
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(22),
      boxShadow: [
        BoxShadow(
          color: ink.withValues(alpha: .07),
          blurRadius: 22,
          offset: const Offset(0, 7),
        ),
      ],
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
  Widget build(BuildContext context) => Container(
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
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      color: online ? const Color(0xffe1f5dc) : const Color(0xffebeeeb),
      borderRadius: BorderRadius.circular(20),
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
                color: online ? const Color(0xff40804e) : muted,
                boxShadow: [
                  if (online)
                    BoxShadow(
                      color: const Color(
                        0xff4bb276,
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
            color: online ? const Color(0xff276342) : muted,
          ),
        ),
      ],
    ),
  );
}

class BrandArtwork extends StatelessWidget {
  const BrandArtwork(this.name, {super.key, required this.size});
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/$name.png',
    width: size,
    height: size,
    cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(
      1,
      1024,
    ),
    fit: BoxFit.contain,
    excludeFromSemantics: true,
  );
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
              if (desktop) ...[
                Image.asset(
                  'assets/cover_$platform.png',
                  cacheWidth: 1100,
                  fit: BoxFit.cover,
                  excludeFromSemantics: true,
                ),
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Color(0x700e1320), Colors.transparent],
                      stops: [0, .75],
                    ),
                  ),
                ),
              ] else ...[
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: art == null
                          ? const [Color(0xff2b373c), Color(0xff909b9e)]
                          : const [Color(0xfffaf6f2), Color(0xffece5dc)],
                    ),
                  ),
                ),
                Positioned(
                  right: box.maxWidth * .02,
                  top: 8,
                  bottom: 8,
                  width: box.maxWidth * .4,
                  child: Image.asset(
                    'assets/$illustration.png',
                    fit: BoxFit.contain,
                    excludeFromSemantics: true,
                  ),
                ),
              ],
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
  padding: const EdgeInsets.fromLTRB(2, 20, 2, 12),
  child: Row(
    children: [
      Expanded(
        child: Text(
          title,
          style: const TextStyle(
            fontSize: 19,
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
