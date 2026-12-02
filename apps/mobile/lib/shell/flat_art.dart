import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';


// Shared flat art system (mirrors apps/client/lib/ui/flat_art.dart).
const primary = Color(0xffd63f2a),
    panel = Color(0xffffffff),
    panel2 = Color(0xfff2f4f7),
    line = Color(0xffe4e7ec),
    selectedSurface = Color(0xfffdefeb),
    bg = Color(0xfff7f8fa),
    _ink = Color(0xff0f172a),
    sky = Color(0xff2e90fa);

/// Flat vector brand art for Kiteclef. Everything here is painted, so it stays
/// sharp at any scale and carries no heavy raster or 3D renders.

// Facet colours of the flat kite (see assets/brand/flat/mark.svg).
const _facetDeep = Color(0xffc2351f),
    _facetBright = Color(0xffe5533b),
    _facetAmber = Color(0xfff8b44b),
    _facetCoral = Color(0xfff0705a);

/// Kite facets in the 64-unit mark grid: tip, left, centre, right, tail.
const _tip = Offset(53, 5),
    _left = Offset(22, 22),
    _centre = Offset(36.5, 27),
    _right = Offset(45.5, 32.5),
    _tail = Offset(30, 40);

void _facets(Canvas canvas) {
  Path tri(Offset a, Offset b, Offset c) => Path()
    ..moveTo(a.dx, a.dy)
    ..lineTo(b.dx, b.dy)
    ..lineTo(c.dx, c.dy)
    ..close();
  canvas
    ..drawPath(tri(_tip, _left, _centre), Paint()..color = _facetDeep)
    ..drawPath(tri(_tip, _centre, _right), Paint()..color = _facetBright)
    ..drawPath(tri(_left, _tail, _centre), Paint()..color = _facetAmber)
    ..drawPath(tri(_centre, _tail, _right), Paint()..color = _facetCoral);
}

/// Paints the four-facet kite (no line) centred on [c] with half-height [r].
void paintKite(Canvas canvas, Offset c, double r) {
  final scale = 2 * r / 35;
  canvas.save();
  canvas.translate(c.dx, c.dy);
  canvas.scale(scale);
  canvas.translate(-37.5, -22.5);
  _facets(canvas);
  canvas.restore();
}

/// The Kiteclef mark: the faceted kite whose line folds into a clef loop.
class KiteMark extends StatelessWidget {
  const KiteMark({super.key, required this.size});
  final double size;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: CustomPaint(size: Size.square(size), painter: const _KitePainter()),
  );
}

class _KitePainter extends CustomPainter {
  const _KitePainter();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.shortestSide / 64);
    canvas.drawPath(
      Path()
        ..moveTo(30, 40)
        ..cubicTo(27.5, 44.5, 22, 43, 20.5, 47.5)
        ..cubicTo(19, 52.5, 24.5, 56.5, 27, 52.5)
        ..cubicTo(29.5, 48.5, 24, 45, 19.5, 48.5)
        ..cubicTo(16, 51.5, 14.5, 56, 12.5, 59.5),
      Paint()
        ..color = primary
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 3.2,
    );
    _facets(canvas);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Flat spot illustration for empty states and feature headers: a soft disc,
/// a white hairline card and the feature glyph in brand vermilion.
class FlatIllustration extends StatelessWidget {
  const FlatIllustration({super.key, required this.icon, required this.size});
  final IconData icon;
  final double size;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: const _SpotPainter(),
        child: Center(
          child: Padding(
            padding: EdgeInsets.only(top: size * .06),
            child: Icon(icon, size: size * .3, color: primary),
          ),
        ),
      ),
    ),
  );
}

class _SpotPainter extends CustomPainter {
  const _SpotPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide, c = size.center(Offset.zero);
    canvas.drawCircle(c, s * .46, Paint()..color = panel2);
    canvas.drawCircle(
      c.translate(s * .2, -s * .22),
      s * .16,
      Paint()..color = selectedSurface,
    );
    final card = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: c.translate(0, s * .06),
        width: s * .58,
        height: s * .46,
      ),
      Radius.circular(s * .08),
    );
    canvas.drawRRect(card, Paint()..color = panel);
    canvas.drawRRect(
      card,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, s * .012),
    );
    paintKite(canvas, c.translate(s * .3, -s * .3), s * .07);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Platform tint used by covers and device tiles.
({Color base, Color soft, Color deep}) platformTint(String? platform) =>
    switch (platform?.toLowerCase()) {
      'macos' || 'darwin' || 'ios' => (
        base: const Color(0xfff0f3ff),
        soft: const Color(0xffe0e7ff),
        deep: const Color(0xffc7d2fe),
      ),
      'windows' || 'win32' => (
        base: const Color(0xffeff8ff),
        soft: const Color(0xffd1e9ff),
        deep: const Color(0xffb2ddff),
      ),
      'linux' => (
        base: const Color(0xfffff6ed),
        soft: const Color(0xffffead5),
        deep: const Color(0xfffddcab),
      ),
      'android' => (
        base: const Color(0xffedfcf2),
        soft: const Color(0xffd3f8df),
        deep: const Color(0xffaaf0c4),
      ),
      _ => (base: bg, soft: panel2, deep: line),
    };

/// Bright flat cover for a device: tinted canvas, large soft geometry, a
/// light dot grid and the kite on its string. No photos, no dark gradients.
class FlatCover extends StatelessWidget {
  const FlatCover({super.key, this.platform});
  final String? platform;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: CustomPaint(
      painter: _CoverPainter(platformTint(platform)),
      child: const SizedBox.expand(),
    ),
  );
}

class _CoverPainter extends CustomPainter {
  const _CoverPainter(this.tint);
  final ({Color base, Color soft, Color deep}) tint;
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return;
    canvas.clipRect(Offset.zero & size);
    canvas.drawRect(Offset.zero & size, Paint()..color = tint.base);
    canvas.drawCircle(Offset(w * .9, h * .08), h * .78, Paint()..color = tint.soft);
    canvas.drawCircle(
      Offset(w * 1.02, h * .98),
      h * .5,
      Paint()..color = tint.deep.withValues(alpha: .7),
    );
    canvas.drawCircle(
      Offset(w * .04, h * 1.04),
      h * .42,
      Paint()..color = tint.soft.withValues(alpha: .8),
    );
    final dot = Paint()..color = tint.deep;
    const gap = 14.0;
    for (var x = w * .05; x < w * .27; x += gap) {
      for (var y = h * .14; y < h * .58; y += gap) {
        canvas.drawCircle(Offset(x, y), 1.15, dot);
      }
    }
    final kite = Offset(w * .82, h * .3);
    final r = (h * .085).clamp(6.0, 22.0).toDouble();
    canvas.drawPath(
      Path()
        ..moveTo(-w * .02, h * .86)
        ..cubicTo(w * .3, h * .62, w * .58, h * 1.0, kite.dx - r * .3, kite.dy + r),
      Paint()
        ..color = primary.withValues(alpha: .38)
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 1.4,
    );
    paintKite(canvas, kite, r);
  }

  @override
  bool shouldRepaint(covariant _CoverPainter old) => old.tint != tint;
}

/// Login / registration hero: two flat screens joined by the kite's line —
/// "手中牵线，远端响应" — on a bright, airy canvas.
class AuthHeroArt extends StatelessWidget {
  const AuthHeroArt({super.key});
  @override
  Widget build(BuildContext context) => const ExcludeSemantics(
    child: CustomPaint(painter: _HeroPainter(), child: SizedBox.expand()),
  );
}

class _HeroPainter extends CustomPainter {
  const _HeroPainter();

  void _screen(
    Canvas canvas,
    Rect r, {
    required Color accent,
    required Color accentSoft,
    bool chart = false,
  }) {
    final radius = Radius.circular(r.shortestSide * .07);
    final frame = RRect.fromRectAndRadius(r, radius);
    canvas.drawRRect(
      frame.shift(Offset(0, r.height * .035)),
      Paint()..color = const Color(0x0a101828),
    );
    canvas.drawRRect(frame, Paint()..color = panel);
    canvas.drawRRect(
      frame,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    final bar = r.height * .14;
    final u = r.shortestSide;
    for (final (i, c) in [
      const Color(0xfffda29b),
      const Color(0xfffedf89),
      const Color(0xffa6f4c5),
    ].indexed) {
      canvas.drawCircle(
        Offset(r.left + bar * .55 + i * bar * .42, r.top + bar * .5),
        u * .022,
        Paint()..color = c,
      );
    }
    canvas.drawLine(
      Offset(r.left, r.top + bar),
      Offset(r.right, r.top + bar),
      Paint()
        ..color = line
        ..strokeWidth = 1,
    );
    final body = Rect.fromLTRB(
      r.left + u * .07,
      r.top + bar + u * .07,
      r.right - u * .07,
      r.bottom - u * .07,
    );
    final side = Rect.fromLTWH(
      body.left,
      body.top,
      body.width * .26,
      body.height,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(side, Radius.circular(u * .03)),
      Paint()..color = panel2,
    );
    final main = Rect.fromLTRB(
      side.right + body.width * .05,
      body.top,
      body.right,
      body.bottom,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(main, Radius.circular(u * .03)),
      Paint()..color = accentSoft,
    );
    if (chart) {
      final bars = [.45, .7, .55, .9];
      final bw = main.width / (bars.length * 2 + 1);
      for (final (i, v) in bars.indexed) {
        final left = main.left + bw * (1 + i * 2);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTRB(
              left,
              main.bottom - main.height * .8 * v,
              left + bw,
              main.bottom - main.height * .1,
            ),
            Radius.circular(bw * .3),
          ),
          Paint()..color = accent,
        );
      }
    } else {
      for (var i = 0; i < 3; i++) {
        final y = main.top + main.height * (.22 + i * .24);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              main.left + main.width * .1,
              y,
              main.width * (i == 0 ? .62 : .8 - i * .14),
              main.height * .1,
            ),
            Radius.circular(main.height * .05),
          ),
          Paint()..color = i == 0 ? accent : Colors.white,
        );
      }
    }
    for (var i = 0; i < 3; i++) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(
            side.left + side.width * .18,
            side.top + side.height * (.16 + i * .22),
            side.width * .64,
            side.height * .08,
          ),
          Radius.circular(side.height * .04),
        ),
        Paint()..color = line,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    if (w <= 0 || h <= 0) return;
    final m = math.min(w, h);
    canvas.clipRect(Offset.zero & size);
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xfff4f6fa));
    canvas.drawCircle(
      Offset(w * .78, h * .26),
      m * .42,
      Paint()..color = const Color(0xffe8eeff),
    );
    canvas.drawCircle(
      Offset(w * .14, h * .86),
      m * .3,
      Paint()..color = selectedSurface,
    );
    final dot = Paint()..color = const Color(0xffd5dcef);
    final gap = math.max(10.0, m * .045);
    for (var x = w * .06; x < w * .32; x += gap) {
      for (var y = h * .08; y < h * .36; y += gap) {
        canvas.drawCircle(Offset(x, y), math.max(1.0, m * .005), dot);
      }
    }
    final controller = Rect.fromLTWH(w * .07, h * .5, w * .46, h * .34);
    final remote = Rect.fromLTWH(w * .52, h * .16, w * .4, h * .3);
    final kite = Offset(w * .47, h * .2);
    final r = m * .065;
    final from = Offset(controller.left + controller.width * .62, controller.top);
    canvas.drawPath(
      Path()
        ..moveTo(from.dx, from.dy)
        ..cubicTo(
          from.dx - w * .1,
          from.dy - h * .14,
          kite.dx + w * .06,
          kite.dy + h * .2,
          kite.dx - r * .35,
          kite.dy + r * 1.05,
        ),
      Paint()
        ..color = primary
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = math.max(1.5, m * .008),
    );
    final signal = Paint()
      ..color = sky.withValues(alpha: .55)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = math.max(1.2, m * .006);
    final arc = Path()
      ..moveTo(kite.dx + r * .9, kite.dy - r * .2)
      ..quadraticBezierTo(
        remote.left - w * .02,
        kite.dy - h * .05,
        remote.left + remote.width * .08,
        remote.top - h * .01,
      );
    for (final metric in arc.computeMetrics()) {
      final dash = math.max(4.0, m * .02);
      for (var d = 0.0; d < metric.length; d += dash * 1.8) {
        canvas.drawPath(metric.extractPath(d, d + dash), signal);
      }
    }
    _screen(
      canvas,
      remote,
      accent: const Color(0xff84adff),
      accentSoft: const Color(0xffeef4ff),
      chart: true,
    );
    _screen(
      canvas,
      controller,
      accent: primary.withValues(alpha: .85),
      accentSoft: const Color(0xfffff4f1),
    );
    final cursor = Offset(
      remote.left + remote.width * .72,
      remote.top + remote.height * .62,
    );
    final c = m * .03;
    canvas.drawPath(
      Path()
        ..moveTo(cursor.dx, cursor.dy)
        ..lineTo(cursor.dx, cursor.dy + c * 1.6)
        ..lineTo(cursor.dx + c * .45, cursor.dy + c * 1.15)
        ..lineTo(cursor.dx + c * 1.1, cursor.dy + c * 1.1)
        ..close(),
      Paint()..color = _ink,
    );
    paintKite(canvas, kite, r);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
