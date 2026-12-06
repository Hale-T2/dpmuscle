import 'dart:math' as math;
import 'dart:typed_data';

import 'hand_fit.dart';
import 'hand_model.dart';
import 'muscle_engine.dart';

/// The picture of the two arms, worked out without any drawing library so that
/// the app (lib/ui) and the preview tool (tool/preview.dart) draw the same thing.
///
/// Each forearm and hand is a 3D line figure in its own half of the picture:
/// bones as pale lines, every muscle as a line coloured and thickened by its
/// load. Seen from above (back of the hand, where the extensors run) or as if
/// looking at one's own palms (where the flexors run).

/// Colour (0xAARRGGBB) for a position 0..1 on the load scale: cool grey at
/// rest, through yellow and orange, to red.
int heatArgb(double x, {double alpha = 1}) {
  const stops = [0.0, 0.35, 0.7, 1.0];
  const colors = [
    [0x6B, 0x80, 0x9E],
    [0xFA, 0xD9, 0x40],
    [0xFF, 0x73, 0x1A],
    [0xF2, 0x14, 0x14],
  ];
  final v = x < 0 ? 0.0 : (x > 1 ? 1.0 : x);
  var i = 1;
  while (i < stops.length - 1 && v > stops[i]) {
    i++;
  }
  final t = (v - stops[i - 1]) / (stops[i] - stops[i - 1]);
  int mix(int k) => (colors[i - 1][k] + t * (colors[i][k] - colors[i - 1][k])).round().clamp(0, 255);
  final a = (alpha.clamp(0.0, 1.0) * 255).round();
  return (a << 24) | (mix(0) << 16) | (mix(1) << 8) | mix(2);
}

/// One line of the picture: a polyline with a width and a colour.
class FigureStroke {
  FigureStroke(this.points, this.width, this.argb);
  final Float64List points; // x0, y0, x1, y1, ...
  final double width;
  final int argb;
}

class FigureDot {
  FigureDot(this.x, this.y, this.radius, this.argb);
  final double x, y, radius;
  final int argb;
}

/// Everything to draw, in drawing order (strokes first, then dots).
class FigureFrame {
  final List<FigureStroke> strokes = [];
  final List<FigureDot> dots = [];
}

class ArmFigure {
  ArmFigure(this.model) : _pose = Pose(model);

  final HandModel model;
  final Pose _pose;
  final Float64List _p = Float64List(3), _lm = Float64List(63);
  final Map<bool, List<double>> _bounds = {};

  /// How steeply the figure is looked down on, degrees above the horizontal.
  static const double tilt = 60;

  /// Share of the arm's length that is shown, from the fingertips down.
  static const double shown = 0.66;
  static const int boneArgb = 0xFFD9D2C3;

  // Screen directions in model space, where the forearm points along -y with the palm down and
  // the player's right is -x: (right.x, up.y, up.z, depth.y, depth.z). Nearer points have the
  // larger depth. From below the picture is turned so that the fingers still point up the
  // screen, as when looking at one's own palms.
  List<double> _axes(bool fromBelow) {
    final s = math.sin(tilt * math.pi / 180), c = math.cos(tilt * math.pi / 180);
    return fromBelow ? [1, -s, -c, c, -s] : [-1, -s, c, c, s];
  }

  /// Extent of the resting arm in a view: left, top, right, bottom, in metres.
  List<double> _restBounds(bool fromBelow) => _bounds.putIfAbsent(fromBelow, () {
        final a = _axes(fromBelow);
        model.forward(model.restAngles(), _pose);
        var l = double.infinity, t = double.infinity, r = -double.infinity, b = -double.infinity;
        void add(Ref ref) {
          model.point(_pose, ref, _p, 0);
          final x = _p[0] * a[0], y = -(_p[1] * a[1] + _p[2] * a[2]);
          l = math.min(l, x);
          r = math.max(r, x);
          t = math.min(t, y);
          b = math.max(b, y);
        }

        model.landmarks.forEach(add);
        for (final seg in model.forearm) {
          seg.forEach(add);
        }
        for (final mu in model.muscles) {
          mu.path.forEach(add);
        }
        // The elbow end of the forearm is left out of the picture so that the hand is drawn
        // larger; the muscles simply run off the lower edge.
        const margin = 0.012;
        return [l - margin, t - margin, r + margin, t + shown * (b - t)];
      });

  /// The picture of both arms for an area [width] x [height].
  /// [fullScale] is the load shown as full red (0.15 = 15% of a muscle's peak force).
  FigureFrame build(
    MuscleEngine engine,
    double width,
    double height, {
    required bool fromBelow,
    required double fullScale,
  }) {
    final out = FigureFrame();
    final a = _axes(fromBelow);
    final bounds = _restBounds(fromBelow);
    final bw = bounds[2] - bounds[0], bh = bounds[3] - bounds[1];
    final bcx = 0.5 * (bounds[0] + bounds[2]), bcy = 0.5 * (bounds[1] + bounds[3]);
    final half = width / 2;
    final scale = math.min(half / bw, height / bh);
    final nm = model.muscles.length;
    final depth = Float64List(nm);
    final order = List<int>.generate(nm, (i) => i);
    final boneWide = math.max(3.0, scale * 0.011), boneThin = math.max(2.5, scale * 0.007);
    final base = math.max(1.5, scale * 0.0035);

    for (var side = 0; side < 2; side++) {
      final hand = engine.hands[side];
      final fade = engine.isVisible(side) ? 1.0 : 0.45;
      // The table is a right arm; the left arm is its mirror image. Each arm is centred in its half.
      final flip = side == 0 ? -1.0 : 1.0;
      final cx = (side == 0 ? 0.5 : 1.5) * half, cy = height / 2;
      double sx(Float64List p, int o) => cx + flip * (p[o] * a[0] - bcx) * scale;
      double sy(Float64List p, int o) => cy + (-(p[o + 1] * a[1] + p[o + 2] * a[2]) - bcy) * scale;

      model.forward(hand.fitter.q, _pose);
      final bone = (boneArgb & 0x00FFFFFF) | ((0.55 * fade * 255).round() << 24);
      for (final seg in model.forearm) {
        final pts = Float64List(4);
        for (var k = 0; k < 2; k++) {
          model.point(_pose, seg[k], _p, 0);
          pts[k * 2] = sx(_p, 0);
          pts[k * 2 + 1] = sy(_p, 0);
        }
        out.strokes.add(FigureStroke(pts, boneWide, bone));
      }
      model.landmarkPoints(_pose, _lm);
      for (final b in kSkeleton) {
        out.strokes.add(
          FigureStroke(
            Float64List.fromList([sx(_lm, b[0] * 3), sy(_lm, b[0] * 3), sx(_lm, b[1] * 3), sy(_lm, b[1] * 3)]),
            boneThin,
            bone,
          ),
        );
      }
      // Muscles, the farthest first so that nearer ones are drawn over them.
      final lines = List<Float64List?>.filled(nm, null);
      for (var i = 0; i < nm; i++) {
        final path = model.muscles[i].path;
        final pts = Float64List(path.length * 2);
        var d = 0.0;
        for (var k = 0; k < path.length; k++) {
          model.point(_pose, path[k], _p, 0);
          pts[k * 2] = sx(_p, 0);
          pts[k * 2 + 1] = sy(_p, 0);
          d += _p[1] * a[3] + _p[2] * a[4];
        }
        depth[i] = d / math.max(1, path.length);
        lines[i] = pts;
      }
      order.sort((x, y) => depth[x].compareTo(depth[y]));
      for (final i in order) {
        final pts = lines[i]!;
        if (pts.length < 4) continue;
        final level = loadLevel(hand.shown[i], fullScale);
        out.strokes.add(
          FigureStroke(pts, base * (1.0 + 3.2 * level), heatArgb(level, alpha: (0.38 + 0.62 * level) * fade)),
        );
      }
      // Fingertips that are pressing a key.
      for (var f = 0; f < 5; f++) {
        if (hand.forces[f] > 0.3) {
          final o = kTips[f] * 3;
          out.dots.add(
            FigureDot(sx(_lm, o), sy(_lm, o), base * 2.6, heatArgb(math.min(hand.forces[f] / 10, 1), alpha: 0.9)),
          );
        }
      }
    }
    return out;
  }
}
