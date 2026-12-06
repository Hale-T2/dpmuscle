import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../muscle/arm_figure.dart';
import '../muscle/hand_fit.dart';
import '../muscle/muscle_engine.dart';
import 'theme.dart';

/// Colour for a position 0..1 on the load scale: cool grey at rest, through
/// yellow and orange, to red.
Color heatColor(double x, {double alpha = 1}) => Color(heatArgb(x, alpha: alpha));

/// Draws the 21-point skeleton of each tracked hand over the camera picture.
class HandOverlayPainter extends CustomPainter {
  HandOverlayPainter({required this.engine, required this.mirror, required Listenable repaint})
      : super(repaint: repaint);
  final MuscleEngine engine;

  /// True for the front camera, whose preview is shown mirrored.
  final bool mirror;

  static const List<Color> _colors = [Palette.felt, Palette.brass];

  @override
  void paint(Canvas canvas, Size size) {
    final lw = (size.height / 260).clamp(2.0, 6.0);
    for (var s = 0; s < 2; s++) {
      final img = engine.hands[s].image;
      if (img == null || !engine.isVisible(s)) continue;
      Offset pt(int i) => Offset((mirror ? 1 - img[i * 3] : img[i * 3]) * size.width, img[i * 3 + 1] * size.height);
      final path = Path();
      for (final b in kSkeleton) {
        final a = pt(b[0]), c = pt(b[1]);
        path
          ..moveTo(a.dx, a.dy)
          ..lineTo(c.dx, c.dy);
      }
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;
      canvas
        ..drawPath(
          path,
          stroke
            ..color = const Color(0x8C000000)
            ..strokeWidth = lw + 2,
        )
        ..drawPath(
          path,
          stroke
            ..color = _colors[s]
            ..strokeWidth = lw,
        );
      final dot = Paint()..color = const Color(0xFFFFFFFF);
      for (var i = 0; i < 21; i++) {
        canvas.drawCircle(pt(i), lw * 0.7, dot);
      }
      // Mark the fingertips that are pressing a key right now.
      for (var f = 0; f < 5; f++) {
        final force = engine.hands[s].forces[f];
        if (force > 0.3) {
          canvas.drawCircle(
            pt(kTips[f]),
            lw * (1.6 + math.min(force, 12) * 0.25),
            Paint()
              ..color = heatColor(math.min(force / 10, 1), alpha: 0.85)
              ..style = PaintingStyle.stroke
              ..strokeWidth = lw * 0.8,
          );
        }
      }
      final label = TextPainter(
        text: TextSpan(
          text: s == 0 ? 'left' : 'right',
          style: TextStyle(color: _colors[s], fontSize: 14, fontWeight: FontWeight.w600),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final w = pt(0);
      label.paint(
        canvas,
        Offset(
          (w.dx - label.width / 2).clamp(0.0, math.max(0.0, size.width - label.width)),
          math.min(w.dy + 8, size.height - label.height),
        ),
      );
    }
  }

  @override
  bool shouldRepaint(HandOverlayPainter old) => old.engine != engine || old.mirror != mirror;
}

/// The two forearms and hands as a 3D line figure (see [ArmFigure]).
class ArmsPainter extends CustomPainter {
  ArmsPainter({
    required this.engine,
    required this.figure,
    required this.fromBelow,
    required this.fullScale,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final MuscleEngine engine;
  final ArmFigure figure;
  final bool fromBelow;

  /// Load shown as full red (e.g. 0.15 = 15% of a muscle's peak force).
  final double fullScale;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = figure.build(engine, size.width, size.height, fromBelow: fromBelow, fullScale: fullScale);
    canvas.clipRect(Offset.zero & size); // the forearms run off the lower edge
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final s in frame.strokes) {
      final p = s.points;
      final path = Path()..moveTo(p[0], p[1]);
      for (var i = 2; i < p.length; i += 2) {
        path.lineTo(p[i], p[i + 1]);
      }
      canvas.drawPath(
        path,
        stroke
          ..color = Color(s.argb)
          ..strokeWidth = s.width,
      );
    }
    final fill = Paint();
    for (final d in frame.dots) {
      canvas.drawCircle(Offset(d.x, d.y), d.radius, fill..color = Color(d.argb));
    }
  }

  @override
  bool shouldRepaint(ArmsPainter old) =>
      old.engine != engine || old.fromBelow != fromBelow || old.fullScale != fullScale;
}

/// Bars for the six muscle groups of one hand, the key force on it and its
/// three busiest muscles.
class BarsPainter extends CustomPainter {
  BarsPainter({required this.engine, required this.side, required this.fullScale, required Listenable repaint})
      : super(repaint: repaint);

  final MuscleEngine engine;
  final int side; // 0 left, 1 right
  final double fullScale;

  static final Map<String, TextPainter> _labels = {};

  static TextPainter _text(String s, TextStyle style, {bool cache = false}) {
    if (cache) {
      final hit = _labels[s];
      if (hit != null) return hit;
    }
    final tp = TextPainter(
      text: TextSpan(text: s, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout();
    if (cache) _labels[s] = tp;
    return tp;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final model = engine.model;
    final hand = engine.hands[side];
    final seen = engine.isVisible(side);
    final total = hand.forces.reduce((a, b) => a + b);
    final title = side == 0 ? 'LEFT HAND' : 'RIGHT HAND';
    _text(title, kTitle.copyWith(fontSize: 15), cache: true).paint(canvas, Offset.zero);
    final note = !seen ? 'not in view' : (total > 0.05 ? 'key force ${total.toStringAsFixed(1)} N' : '');
    if (note.isNotEmpty) {
      final tp = _text(note, kMuted.copyWith(fontFeatures: kTabular));
      tp.paint(canvas, Offset(size.width - tp.width, 2));
    }
    final levels = engine.groupLevels(side);
    final rowsTop = 26.0, rowsBottom = size.height - 22;
    final rowH = (rowsBottom - rowsTop) / levels.length;
    final labelW = math.min(150.0, size.width * 0.34), numW = 44.0;
    final barLeft = labelW + 8, barW = math.max(10.0, size.width - barLeft - numW - 6);
    final barH = math.min(16.0, rowH - 6);
    final track = Paint()..color = Palette.line;
    for (var g = 0; g < levels.length; g++) {
      final y = rowsTop + g * rowH + (rowH - barH) / 2;
      final label = _text(model.groups[g], kMuted, cache: true);
      label.paint(canvas, Offset(0, y + (barH - label.height) / 2));
      final r = Radius.circular(barH / 2);
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(barLeft, y, barW, barH), r), track);
      final frac = (levels[g] / fullScale).clamp(0.0, 1.0);
      if (frac > 0.004) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(barLeft, y, math.max(barH, barW * frac), barH), r),
          Paint()..color = heatColor(loadLevel(levels[g], fullScale)),
        );
      }
      final pct = _text('${(levels[g] * 100).round()}%', kBody.copyWith(fontFeatures: kTabular));
      pct.paint(canvas, Offset(size.width - pct.width, y + (barH - pct.height) / 2));
    }
    final top = [
      for (final m in engine.strongest(side, 3))
        if (m.$2 > 0.02) '${muscleLabel(m.$1)} ${(m.$2 * 100).round()}%',
    ];
    final foot = _text(top.isEmpty ? 'at rest' : 'busiest: ${top.join(',  ')}', kMuted.copyWith(fontSize: 12));
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, size.height - 20, size.width, 20));
    foot.paint(canvas, Offset(0, size.height - 18));
    canvas.restore();
  }

  @override
  bool shouldRepaint(BarsPainter old) => old.engine != engine || old.side != side || old.fullScale != fullScale;
}

/// The colour key: a strip from rest to full scale.
class ScalePainter extends CustomPainter {
  const ScalePainter();

  @override
  void paint(Canvas canvas, Size size) {
    for (var x = 0.0; x < size.width; x += 2) {
      canvas.drawRect(Rect.fromLTWH(x, 0, 2.5, size.height), Paint()..color = heatColor(x / size.width));
    }
  }

  @override
  bool shouldRepaint(ScalePainter old) => false;
}
