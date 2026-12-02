import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart' show userActionError;

const bg = Color(0xfff7f8fa),
    panel = Color(0xffffffff),
    panel2 = Color(0xfff0f2f5),
    line = Color(0xffe1e5eb),
    primary = Color(0xff3668d6),
    mint = primary,
    selectedSurface = Color(0xffe9eef9),
    onlineDot = Color(0xff328356),
    ink = Color(0xff242831),
    muted = Color(0xff616975),
    faint = Color(0xff677280),
    amber = Color(0xff8b5d1d),
    danger = Color(0xffad3438);
final mono = TextStyle(
  fontFamily: 'monospace',
  color: muted,
  fontSize: 12,
  letterSpacing: .3,
);
ThemeData deskTheme() {
  final colors =
      ColorScheme.fromSeed(
        seedColor: mint,
        brightness: Brightness.light,
      ).copyWith(
        primary: mint,
        onPrimary: Colors.white,
        primaryContainer: selectedSurface,
        onPrimaryContainer: primary,
        secondary: primary,
        onSecondary: Colors.white,
        secondaryContainer: selectedSurface,
        onSecondaryContainer: primary,
        surfaceContainerHighest: panel2,
        onSurfaceVariant: muted,
        surfaceTint: Colors.transparent,
        surface: panel,
        onSurface: ink,
        outline: line,
        error: danger,
      );
  return ThemeData(
    colorScheme: colors,
    scaffoldBackgroundColor: bg,
    useMaterial3: true,
    fontFamily: 'Inter',
    fontFamilyFallback: const [
      'PingFang SC',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
      'Arial',
    ],
    dividerColor: line,
    iconTheme: const IconThemeData(color: muted, size: 19),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: panel,
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 13),
      isDense: true,
      hintStyle: const TextStyle(color: faint),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: mint),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: mint,
        foregroundColor: Colors.white,
        minimumSize: const Size(68, 40),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ink,
        side: const BorderSide(color: line),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        minimumSize: const Size(64, 38),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: const BorderSide(color: line),
      ),
    ),
  );
}

class StudioGraphic extends StatelessWidget {
  const StudioGraphic(
    this.asset, {
    super.key,
    required this.size,
    required this.fallback,
  });
  final String asset;
  final double size;
  final IconData fallback;
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/studio/$asset.png',
    width: size,
    height: size,
    fit: BoxFit.contain,
    excludeFromSemantics: true,
    errorBuilder: (_, _, _) => SizedBox(
      width: size,
      height: size,
      child: Icon(fallback, size: size * .58, color: primary),
    ),
  );
}

class Brand extends StatelessWidget {
  const Brand({super.key, this.compact = false});
  final bool compact;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      const StudioGraphic(
        'brand',
        size: 32,
        fallback: Icons.important_devices_rounded,
      ),
      if (!compact) ...[
        const SizedBox(width: 9),
        const Text(
          '筝序 · Kiteclef',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            letterSpacing: -.5,
            color: ink,
          ),
        ),
      ],
    ],
  );
}

class PageTitle extends StatelessWidget {
  const PageTitle(this.title, {super.key, this.subtitle, this.trailing});
  final String title;
  final String? subtitle;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(
                fontSize: 25,
                height: 1.22,
                fontWeight: FontWeight.w700,
                letterSpacing: -.8,
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 7),
              Text(
                subtitle!,
                style: const TextStyle(color: muted, fontSize: 13),
              ),
            ],
          ],
        ),
      ),
      ?trailing,
    ],
  );
}

class ProductCard extends StatelessWidget {
  const ProductCard(
    this.child, {
    super.key,
    this.padding = const EdgeInsets.all(20),
  });
  final Widget child;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => Surface(child, padding: padding);
}

BoxDecoration cardDecoration({Color color = panel, bool hover = false}) =>
    BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: hover ? const Color(0xffc5d2e8) : const Color(0xffe6e9f0),
        width: .7,
      ),
      boxShadow: [
        BoxShadow(
          color: const Color(0xff253650).withValues(alpha: hover ? .10 : .055),
          blurRadius: hover ? 18 : 12,
          offset: Offset(0, hover ? 5 : 3),
        ),
        const BoxShadow(
          color: Color(0x05ffffff),
          blurRadius: 1,
          offset: Offset(0, -1),
        ),
      ],
    );

class Surface extends StatelessWidget {
  const Surface(
    this.child, {
    super.key,
    this.padding = const EdgeInsets.all(19),
    this.color = panel,
  });
  final Widget child;
  final EdgeInsets padding;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
    padding: padding,
    decoration: cardDecoration(color: color),
    child: Material(type: MaterialType.transparency, child: child),
  );
}

class ChipLabel extends StatelessWidget {
  const ChipLabel(this.text, {super.key, this.color = mint, this.dot = false});
  final String text;
  final Color color;
  final bool dot;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .1),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (dot) ...[
          Icon(Icons.circle, size: 7, color: text == '在线' ? onlineDot : color),
          const SizedBox(width: 6),
        ],
        Text(
          text,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    ),
  );
}

class TitleText extends StatelessWidget {
  const TitleText(this.text, {super.key, this.size = 25});
  final String text;
  final double size;
  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      fontSize: size,
      fontWeight: FontWeight.w700,
      letterSpacing: -.6,
      height: 1.2,
    ),
  );
}

class Field extends StatelessWidget {
  const Field(this.label, this.input, {super.key});
  final String label;
  final Widget input;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 15),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 12,
            color: muted,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 7),
        input,
      ],
    ),
  );
}

Color pathColor(String? p) => switch (p) {
  'LAN' => mint,
  'IPv6' => const Color(0xff545f80),
  'P2P' => const Color(0xff336884),
  'RELAY' => amber,
  _ => muted,
};
String abbr(String? s) => s == null
    ? '—'
    : s.length < 20
    ? s
    : '${s.substring(0, 8)}…${s.substring(s.length - 6)}';
void message(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
}

Future<void> action(BuildContext context, Future<void> Function() f) async {
  try {
    await f();
  } catch (e) {
    if (context.mounted) message(context, userActionError(e));
  }
}
