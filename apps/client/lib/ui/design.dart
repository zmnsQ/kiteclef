import 'package:material_ui/material_ui.dart';

import '../rpc/node_rpc_client.dart' show userActionError;
import 'flat_art.dart';

/// Kiteclef "Modern Airy Flat" tokens.
///
/// A bright ice-grey canvas, white panels separated by hairlines instead of
/// heavy shadows, slate ink for text and a single vermilion accent taken from
/// the kite mark. Every text/background pairing below meets WCAG AA.
const bg = Color(0xfff7f8fa),
    panel = Color(0xffffffff),
    panel2 = Color(0xfff2f4f7),
    line = Color(0xffe4e7ec),
    hairline = Color(0x140f172a),
    primary = Color(0xffd63f2a),
    primaryInk = Color(0xffc2351f),
    mint = primary,
    selectedSurface = Color(0xfffdefeb),
    onlineDot = Color(0xff12a150),
    success = Color(0xff067647),
    successSurface = Color(0xffecfdf3),
    ink = Color(0xff0f172a),
    muted = Color(0xff475467),
    faint = Color(0xff667085),
    amber = Color(0xffb54708),
    amberSurface = Color(0xfffffaeb),
    danger = Color(0xffd92d20),
    sky = Color(0xff2e90fa);
const _sansFallback = [
  'PingFang SC',
  'Microsoft YaHei',
  'Noto Sans CJK SC',
  'Arial',
];
final mono = TextStyle(
  fontFamily: 'monospace',
  color: muted,
  fontSize: 12,
  letterSpacing: .3,
);

/// Soft elevation used by floating layers only (menus, dialogs, docks).
const floatShadow = [
  BoxShadow(color: Color(0x0f101828), blurRadius: 24, offset: Offset(0, 8)),
  BoxShadow(color: Color(0x08101828), blurRadius: 4, offset: Offset(0, 1)),
];

ThemeData deskTheme() {
  final colors =
      ColorScheme.fromSeed(
        seedColor: mint,
        brightness: Brightness.light,
      ).copyWith(
        primary: mint,
        onPrimary: Colors.white,
        primaryContainer: selectedSurface,
        onPrimaryContainer: primaryInk,
        secondary: primaryInk,
        onSecondary: Colors.white,
        secondaryContainer: selectedSurface,
        onSecondaryContainer: primaryInk,
        surfaceContainerLowest: panel,
        surfaceContainerLow: bg,
        surfaceContainer: panel2,
        surfaceContainerHigh: panel2,
        surfaceContainerHighest: panel2,
        outlineVariant: line,
        onSurfaceVariant: muted,
        surfaceTint: Colors.transparent,
        surface: panel,
        onSurface: ink,
        outline: line,
        error: danger,
      );
  final radius8 = BorderRadius.circular(8);
  const label = TextStyle(
    fontFamily: 'Inter',
    fontFamilyFallback: _sansFallback,
    fontWeight: FontWeight.w600,
    fontSize: 14,
    letterSpacing: -.1,
  );
  return ThemeData(
    colorScheme: colors,
    scaffoldBackgroundColor: bg,
    useMaterial3: true,
    fontFamily: 'Inter',
    fontFamilyFallback: _sansFallback,
    dividerColor: line,
    hoverColor: ink.withValues(alpha: .04),
    highlightColor: ink.withValues(alpha: .05),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: primaryInk,
      selectionColor: primary.withValues(alpha: .18),
      selectionHandleColor: primaryInk,
    ),
    iconTheme: const IconThemeData(color: muted, size: 19),
    dividerTheme: const DividerThemeData(color: line, thickness: .8),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: panel,
      hoverColor: bg,
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 13),
      isDense: true,
      hintStyle: const TextStyle(color: faint),
      labelStyle: const TextStyle(color: muted),
      border: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: line),
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: panel2),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: mint, width: 1.4),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: danger),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: radius8,
        borderSide: const BorderSide(color: danger, width: 1.4),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: mint,
        foregroundColor: Colors.white,
        disabledBackgroundColor: panel2,
        disabledForegroundColor: faint,
        minimumSize: const Size(68, 40),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: radius8),
        textStyle: label,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ink,
        backgroundColor: panel,
        side: const BorderSide(color: line),
        shape: RoundedRectangleBorder(borderRadius: radius8),
        minimumSize: const Size(64, 38),
        textStyle: label.copyWith(fontWeight: FontWeight.w500),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: primaryInk,
        shape: RoundedRectangleBorder(borderRadius: radius8),
        textStyle: label.copyWith(fontSize: 13),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: muted,
        highlightColor: ink.withValues(alpha: .06),
        shape: RoundedRectangleBorder(borderRadius: radius8),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        backgroundColor: panel,
        foregroundColor: muted,
        selectedBackgroundColor: selectedSurface,
        selectedForegroundColor: primaryInk,
        side: const BorderSide(color: line),
        shape: RoundedRectangleBorder(borderRadius: radius8),
        textStyle: label.copyWith(fontSize: 13),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: const WidgetStatePropertyAll(Colors.white),
      trackColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled)
            ? (s.contains(WidgetState.selected)
                  ? primary.withValues(alpha: .35)
                  : panel2)
            : s.contains(WidgetState.selected)
            ? primary
            : const Color(0xffd0d5dd),
      ),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: const BorderSide(color: Color(0xffd0d5dd), width: 1.4),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: primary,
      linearTrackColor: panel2,
      circularTrackColor: panel2,
    ),
    listTileTheme: const ListTileThemeData(
      iconColor: muted,
      subtitleTextStyle: TextStyle(color: muted, fontSize: 12.5),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: ink.withValues(alpha: .92),
        borderRadius: BorderRadius.circular(6),
      ),
      textStyle: const TextStyle(color: Colors.white, fontSize: 12),
      waitDuration: const Duration(milliseconds: 350),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: ink,
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      elevation: 0,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: panel,
      elevation: 6,
      shadowColor: const Color(0x29101828),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: line),
      ),
      textStyle: const TextStyle(color: ink, fontSize: 13),
    ),
    menuTheme: const MenuThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(panel),
        surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
      ),
    ),
    cardTheme: CardThemeData(
      color: panel,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: line),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: panel,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: const Color(0x33101828),
      barrierColor: const Color(0x520f172a),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: line),
      ),
    ),
  );
}

/// Flat brand graphic. The [asset] names keep the historical studio names so
/// callers stay unchanged, but everything is painted as crisp vectors now.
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
  Widget build(BuildContext context) {
    if (asset == 'brand') return KiteMark(size: size);
    if (size <= 30) {
      return SizedBox.square(
        dimension: size,
        child: Icon(
          fallback,
          size: size * .86,
          color: IconTheme.of(context).color ?? muted,
        ),
      );
    }
    return FlatIllustration(icon: fallback, size: size);
  }
}

class Brand extends StatelessWidget {
  const Brand({super.key, this.compact = false});
  final bool compact;
  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    alignment: Alignment.centerLeft,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const KiteMark(size: 30),
        if (!compact) ...[
          const SizedBox(width: 9),
          const Text.rich(
            TextSpan(
              children: [
                TextSpan(text: '筝序'),
                TextSpan(
                  text: ' · ',
                  style: TextStyle(color: faint, fontWeight: FontWeight.w400),
                ),
                TextSpan(text: 'Kiteclef'),
              ],
            ),
            semanticsLabel: '筝序 · Kiteclef',
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              letterSpacing: -.3,
              color: ink,
            ),
          ),
        ],
      ],
    ),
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
                fontSize: 24,
                height: 1.22,
                color: ink,
                fontWeight: FontWeight.w700,
                letterSpacing: -.6,
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 6),
              Text(
                subtitle!,
                style: const TextStyle(color: muted, fontSize: 13, height: 1.45),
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

/// Flat card: white fill, 1px hairline, no resting shadow. Hover lifts gently.
BoxDecoration cardDecoration({Color color = panel, bool hover = false}) =>
    BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: hover ? const Color(0xffd0d5dd) : line),
      boxShadow: hover
          ? const [
              BoxShadow(
                color: Color(0x0d101828),
                blurRadius: 16,
                offset: Offset(0, 4),
              ),
            ]
          : null,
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
  Widget build(BuildContext context) {
    // Tinted badge: the hue stays recognisable, the text is deepened for AA.
    final textColor = Color.lerp(color, ink, .22)!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Icon(Icons.circle, size: 6, color: text == '在线' ? onlineDot : color),
            const SizedBox(width: 5),
          ],
          Text(
            text,
            style: TextStyle(
              fontSize: 11,
              height: 1.3,
              fontWeight: FontWeight.w600,
              color: textColor,
            ),
          ),
        ],
      ),
    );
  }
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
      color: ink,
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
            fontSize: 12.5,
            color: ink,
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
  'LAN' => success,
  'IPv6' => const Color(0xff4e5ba6),
  'P2P' => const Color(0xff1570ef),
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
