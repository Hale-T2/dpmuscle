import 'dart:math' as math;
import 'dart:typed_data';

import '../audio/audio_analyzer.dart';
import 'hand_fit.dart';
import 'hand_model.dart';
import 'keyboard_map.dart';
import 'muscle_engine.dart';

/// A made-up player, for the self-tests and for trying the app without a
/// camera or an instrument (Demo mode).
///
/// The player is the hand model itself: its fingers are driven through
/// scripted keystrokes and its landmarks are handed to the program as if a
/// camera had seen them, turned to an arbitrary viewing angle and with a
/// little noise added.
class ScoreNote {
  const ScoreNote(this.t, this.hand, this.finger, this.key, this.velocity);
  final double t; // when the key reaches the bottom and the note sounds
  final int hand; // 0 left, 1 right
  final int finger; // 0 thumb .. 4 little finger
  final int key; // MIDI note number
  final int velocity; // MIDI key velocity
}

/// A made-up piano and camera, so that the made-up player's hands sit over
/// real keys and are seen from a real viewpoint. Distances in metres: x along
/// the keyboard from the left edge of middle C, y from the front edge of the
/// keys toward the music stand, z up from the key tops.
class KeyboardScene {
  const KeyboardScene(
      {required this.eye, required this.target, this.fov = 70, this.aspect = 16 / 9, this.noise = 0.0025});

  /// Camera position and the point it looks at.
  final List<double> eye, target;

  /// Horizontal field of view in degrees, and picture width / height.
  final double fov, aspect;

  /// Random error added to every landmark's place in the picture, as a share of the picture's width.
  final double noise;

  /// A tablet on a stand at the bass end, looking along the keyboard.
  static const KeyboardScene fromTheBassEnd = KeyboardScene(eye: [-0.95, -0.22, 0.50], target: [0.05, 0.03, 0.0]);

  /// A tablet on the music stand, looking down at the keys.
  static const KeyboardScene fromTheMusicStand =
      KeyboardScene(eye: [0.02, 0.40, 0.55], target: [0.0, 0.03, 0.0], fov: 95);

  /// Where a point lands in the picture: x and y from 0 to 1 (outside that range if out of view).
  (double, double) project(double x, double y, double z) {
    var fx = target[0] - eye[0], fy = target[1] - eye[1], fz = target[2] - eye[2];
    final fl = math.sqrt(fx * fx + fy * fy + fz * fz);
    fx /= fl;
    fy /= fl;
    fz /= fl;
    // right = forward x up, with up = +z
    var rx = fy, ry = -fx, rz = 0.0;
    final rl = math.max(math.sqrt(rx * rx + ry * ry), 1e-9);
    rx /= rl;
    ry /= rl;
    final ux = ry * fz - rz * fy, uy = rz * fx - rx * fz, uz = rx * fy - ry * fx;
    final dx = x - eye[0], dy = y - eye[1], dz = z - eye[2];
    final depth = math.max(dx * fx + dy * fy + dz * fz, 1e-3);
    final focal = 0.5 / math.tan(fov * math.pi / 360);
    return (
      0.5 + focal * (dx * rx + dy * ry + dz * rz) / depth,
      0.5 - focal * aspect * (dx * ux + dy * uy + dz * uz) / depth,
    );
  }
}

class SyntheticPlayer {
  SyntheticPlayer(this.model, this.score, {this.noise = 0.0008, int seed = 3, this.scene})
      : _fitter = HandFitter(model),
        _rnd = math.Random(seed) {
    _findPressJoints();
    if (scene != null) {
      _spreadFingers();
      _planHands();
    }
  }

  /// If given, the hands are placed over the keys they play and seen through this camera.
  /// Without it the picture is a flat view of the two hands side by side.
  final KeyboardScene? scene;

  static const double pressAngle = 0.30; // rad the striking knuckle turns
  static const double down = 0.055, held = 0.16, up = 0.10; // s: key descent, time at the bottom, release

  final HandModel model;
  final List<ScoreNote> score;
  final double noise; // m, random error added to every landmark coordinate
  final HandFitter _fitter;
  final math.Random _rnd;
  final List<int> _pressJoint = List.filled(5, 0);
  final List<double> _pressSign = List.filled(5, 1);

  static final List<Float64List> _views = [_rotation(-0.4, -0.6, -0.2), _rotation(0.5, -0.7, 0.3)];

  static Float64List _rotation(double yaw, double pitch, double roll) {
    final cy = math.cos(yaw), sy = math.sin(yaw), cp = math.cos(pitch), sp = math.sin(pitch);
    final cr = math.cos(roll), sr = math.sin(roll);
    // Rz(yaw) * Ry(pitch) * Rx(roll)
    return Float64List.fromList([
      cy * cp, cy * sp * sr - sy * cr, cy * sp * cr + sy * sr, //
      sy * cp, sy * sp * sr + cy * cr, sy * sp * cr - cy * sr, //
      -sp, cp * sr, cp * cr,
    ]);
  }

  static double _smooth(double x) {
    final v = x < 0 ? 0.0 : (x > 1 ? 1.0 : x);
    return v * v * (3 - 2 * v);
  }

  /// 0..1 depth of a keystroke that reaches the bottom at dt = 0.
  static double _pulse(double dt) {
    if (dt < -down) return 0;
    if (dt < 0) return _smooth((dt + down) / down);
    if (dt < held) return 1;
    return 1 - _smooth((dt - held) / up);
  }

  /// For each finger, the joint (and turning direction) that best moves its tip toward the palm side.
  void _findPressJoints() {
    const w = HandModel.wristJoints;
    final rest = model.restAngles();
    final base = _fitter.palmLandmarks(rest);
    const groups = [
      [0, 1, 2, 3],
      [4],
      [8],
      [12],
      [16],
    ];
    for (var f = 0; f < 5; f++) {
      var best = 0.0;
      _pressJoint[f] = groups[f][0] + w;
      for (final g in groups[f]) {
        for (final sign in const [1.0, -1.0]) {
          final q = Float64List.fromList(rest);
          final j = g + w;
          q[j] = (q[j] + sign * 0.2).clamp(model.joints[j].lo, model.joints[j].hi);
          final moved = _fitter.palmLandmarks(q);
          final move = (moved[kTips[f] * 3 + 2] - base[kTips[f] * 3 + 2]) * _fitter.curlSign;
          if (move > best) {
            best = move;
            _pressJoint[f] = j;
            _pressSign[f] = sign;
          }
        }
      }
    }
  }

  /// Sideways knuckle angles that spread the fingers over neighbouring keys (only with a scene).
  /// The model's resting hand holds its fingers together, closer than a key's width.
  final Float64List _spread = Float64List(23);

  void _spreadFingers() {
    const spacing = 0.022; // m between neighbouring fingertips, about one white key
    final joints = <int>[
      for (final name in const ['mcp2_abduction', 'mcp3_abduction', 'mcp4_abduction', 'mcp5_abduction'])
        model.joints.indexWhere((j) => j.name == name),
    ];
    if (joints.contains(-1)) return;
    final rest = model.restAngles();
    final base = _fitter.palmLandmarks(rest);
    final thumb = base[4 * 3] >= 0 ? 1.0 : -1.0;
    final at = <double>[], perRad = <double>[];
    for (var f = 1; f < 5; f++) {
      final q = Float64List.fromList(rest);
      q[joints[f - 1]] += 0.1;
      at.add(base[kTips[f] * 3] * thumb); // positive toward the thumb
      perRad.add((_fitter.palmLandmarks(q)[kTips[f] * 3] - base[kTips[f] * 3]) * thumb / 0.1);
    }
    // Slide the row of four targets sideways to where the knuckles can best reach it.
    var bestCost = double.infinity;
    for (var shift = -0.03; shift <= 0.03; shift += 0.001) {
      final angles = Float64List(4);
      var cost = 0.0;
      for (var f = 0; f < 4; f++) {
        final target = at[1] + shift + (1 - f) * spacing; // index, middle, ring, little
        final j = model.joints[joints[f]];
        final a = ((target - at[f]) / perRad[f]).clamp(j.lo - rest[joints[f]], j.hi - rest[joints[f]]);
        angles[f] = a;
        final miss = at[f] + a * perRad[f] - target;
        cost += miss * miss;
      }
      if (cost < bestCost) {
        bestCost = cost;
        for (var f = 0; f < 4; f++) {
          _spread[joints[f]] = angles[f];
        }
      }
    }
  }

  /// All 23 joint angles of hand [hand] at time [t].
  Float64List angles(int hand, double t) {
    const w = HandModel.wristJoints;
    final q = model.restAngles();
    for (var j = 0; j < q.length; j++) {
      q[j] += _spread[j];
    }
    final sway = 0.04 * math.sin(1.3 * t + (hand == 1 ? 0 : 1)); // the hand is never perfectly still
    for (var j = w + 4; j < q.length; j += 4) {
      q[j] += sway;
    }
    for (var i = _lowerBound(t - held - up - 0.01); i < score.length; i++) {
      final n = score[i];
      final dt = t - n.t;
      if (dt <= -down - 0.01) break; // the score is in time order: nothing later is under way yet
      if (n.hand != hand || dt >= held + up + 0.01) continue;
      final j = _pressJoint[n.finger];
      q[j] += _pressSign[n.finger] * pressAngle * (0.7 + 0.3 * n.velocity / 127) * _pulse(dt);
    }
    for (var j = w; j < q.length; j++) {
      q[j] = q[j].clamp(model.joints[j].lo, model.joints[j].hi);
    }
    return q;
  }

  double _gauss() {
    final u = math.max(_rnd.nextDouble(), 1e-12), v = _rnd.nextDouble();
    return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
  }

  /// What a tracker would report for hand [hand] at time [t].
  HandObservation observe(int hand, double t) {
    final palm = _fitter.palmLandmarks(angles(hand, t)); // a right hand in its palm frame
    final view = _views[hand];
    final world = Float64List(63), img = Float64List(63);
    final thumb = palm[4 * 3] >= 0 ? 1.0 : -1.0;
    final cx = hand == 1 ? 0.70 : 0.30, toward = hand == 1 ? -1.0 : 1.0;
    for (var i = 0; i < 21; i++) {
      final x = hand == 1 ? palm[i * 3] : -palm[i * 3]; // the left hand is the mirror image
      final y = palm[i * 3 + 1], z = palm[i * 3 + 2];
      world[i * 3] = view[0] * x + view[1] * y + view[2] * z + noise * _gauss();
      world[i * 3 + 1] = view[3] * x + view[4] * y + view[5] * z + noise * _gauss();
      world[i * 3 + 2] = view[6] * x + view[7] * y + view[8] * z + noise * _gauss();
      // Flat picture as seen from above the keys: fingers pointing up the screen, thumbs inward.
      img[i * 3] = cx + toward * thumb * palm[i * 3] * 1.9;
      img[i * 3 + 1] = 0.80 - y * 2.6;
    }
    final sc = scene;
    if (sc != null) {
      final c = _handPlace(hand, t);
      final side = (hand == 1 ? -1.0 : 1.0) * thumb; // thumbs toward each other
      for (var i = 0; i < 21; i++) {
        final (u, v) = sc.project(
          c[0] + side * palm[i * 3],
          c[1] + palm[i * 3 + 1],
          c[2] - _fitter.curlSign * palm[i * 3 + 2],
        );
        img[i * 3] = u + sc.noise * _gauss();
        img[i * 3 + 1] = v + sc.noise * _gauss();
      }
    }
    return HandObservation(img, world);
  }

  // ---- placing the hands over the keys (only with a scene) ----

  final List<List<double>> _placeTimes = [[], []];
  final List<List<Float64List>> _places = [[], []];

  /// For every note, where the hand's wrist must be so that the playing fingertip is on its key.
  void _planHands() {
    final open = model.restAngles();
    for (var j = 0; j < open.length; j++) {
      open[j] += _spread[j];
    }
    final rest = _fitter.palmLandmarks(open);
    final thumb = rest[4 * 3] >= 0 ? 1.0 : -1.0;
    const tipHeight = 0.012; // a resting fingertip floats this far above the keys
    for (var hand = 0; hand < 2; hand++) {
      final side = (hand == 1 ? -1.0 : 1.0) * thumb;
      final mine = [
        for (final n in score)
          if (n.hand == hand) n,
      ];
      var i = 0;
      while (i < mine.length) {
        // keys struck together share one hand position
        var j = i + 1;
        while (j < mine.length && mine[j].t - mine[i].t <= 0.04) {
          j++;
        }
        var x = 0.0, y = 0.0, z = 0.0;
        for (var k = i; k < j; k++) {
          final n = mine[k];
          final tip = kTips[n.finger] * 3;
          final black = Keys.isBlack(n.key);
          x += Keys.position(n.key) - side * rest[tip];
          y += (black ? 0.105 : 0.045) - rest[tip + 1];
          z += (black ? 0.012 : 0.0) + tipHeight + _fitter.curlSign * rest[tip + 2];
        }
        final count = j - i;
        _placeTimes[hand].add(mine[i].t);
        _places[hand].add(Float64List.fromList([x / count, y / count, z / count]));
        i = j;
      }
      if (_places[hand].isEmpty) {
        // a hand with nothing to play rests an octave either side of middle C
        _placeTimes[hand].add(0);
        _places[hand].add(Float64List.fromList([hand == 1 ? 0.10 : -0.20, 0.045 - rest[12 * 3 + 1], tipHeight]));
      }
    }
  }

  /// The wrist position of hand [hand] at time [t]: it stays put through a keystroke and
  /// glides to the next position in time to arrive 60 ms before the note.
  Float64List _handPlace(int hand, double t) {
    final times = _placeTimes[hand], places = _places[hand];
    var i = 0;
    while (i + 1 < times.length && times[i + 1] <= t) {
      i++;
    }
    if (t <= times.first || i + 1 >= times.length) return places[i];
    final start = times[i] + 0.08, end = times[i + 1] - 0.06;
    final x = end <= start ? (t >= times[i + 1] ? 1.0 : 0.0) : _smooth((t - start) / (end - start));
    final a = places[i], b = places[i + 1];
    return Float64List.fromList([a[0] + x * (b[0] - a[0]), a[1] + x * (b[1] - a[1]), a[2] + x * (b[2] - a[2])]);
  }

  /// Index of the first note at or after time [t] (the score is in time order).
  int _lowerBound(double t) {
    var lo = 0, hi = score.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      score[mid].t < t ? lo = mid + 1 : hi = mid;
    }
    return lo;
  }

  /// MIDI-style note starts with t0 <= time < t1.
  List<NoteOnset> onsetsBetween(double t0, double t1) => [
        for (var i = _lowerBound(t0); i < score.length && score[i].t < t1; i++)
          NoteOnset.midi(score[i].t, score[i].key, score[i].velocity),
      ];

  /// (key, time) of the releases with t0 <= time < t1.
  List<(int, double)> releasesBetween(double t0, double t1) => [
        for (var i = _lowerBound(t0 - held); i < score.length && score[i].t + held < t1; i++)
          if (score[i].t + held >= t0) (score[i].key, score[i].t + held),
      ];
}

/// A two-hand pattern that walks through all ten fingers, soft to loud.
List<ScoreNote> demoScore({double start = 1.0, double length = 60.0}) {
  const right = [60, 62, 64, 65, 67], left = [55, 53, 52, 50, 48];
  const velocities = [45, 70, 95, 115];
  final notes = <ScoreNote>[];
  var t = start;
  for (var i = 0; t < start + length; i++) {
    final vel = velocities[(i ~/ 10) % 4];
    final k = i % 10;
    if (k < 5) {
      notes.add(ScoreNote(t, 1, k, right[k], vel));
    } else {
      notes.add(ScoreNote(t, 0, k - 5, left[k - 5], vel));
    }
    if (k == 4 || k == 9) {
      // end each run with a two-finger chord in the other hand
      final other = k == 4 ? 0 : 1;
      final keys = other == 0 ? left : right;
      notes.add(ScoreNote(t + 0.30, other, 0, keys[0], vel));
      notes.add(ScoreNote(t + 0.31, other, 2, keys[2], vel));
      t += 0.35;
    }
    t += 0.30;
  }
  notes.sort((a, b) => a.t.compareTo(b.t));
  return notes;
}

/// A passage that moves over the keyboard: runs, changes of hand position, some black keys and
/// a chord now and then, at about [perSecond] notes a second.
List<ScoreNote> wanderingScore({double start = 1.0, double length = 40, double perSecond = 5, int seed = 7}) {
  final rnd = math.Random(seed);
  const whites = [0, 2, 4, 5, 7, 9, 11];
  int key(int white) =>
      60 +
      12 * (white ~/ 7 - (white < 0 && white % 7 != 0 ? 1 : 0)) +
      whites[white % 7 < 0 ? white % 7 + 7 : white % 7];
  // white-key number of the thumb: right hand's fingers go up from it, left hand's down
  var right = 0, left = -3;
  final notes = <ScoreNote>[];
  var t = start;
  var hand = 1, finger = 0, dir = 1, sinceMove = 0;
  int pitch(int h, int f) {
    var k = key(h == 1 ? right + f : left - f);
    if (rnd.nextDouble() < 0.12 && Keys.isBlack(k + 1)) k += 1; // the black key just above
    return k;
  }

  while (t < start + length) {
    final vel = 40 + rnd.nextInt(70);
    if (++sinceMove > 9 && rnd.nextDouble() < 0.35) {
      // move a hand to a new place on the keyboard
      sinceMove = 0;
      if (rnd.nextBool()) {
        right = (right + rnd.nextInt(9) - 4).clamp(-1, 16);
      } else {
        left = (left + rnd.nextInt(9) - 4).clamp(-22, right - 3);
      }
      t += 0.25;
    }
    if (rnd.nextDouble() < 0.08) {
      final h = rnd.nextBool() ? 1 : 0;
      for (final f in const [0, 2, 4]) {
        notes.add(ScoreNote(t + 0.004 * f, h, f, key(h == 1 ? right + f : left - f), vel));
      }
      t += 2 / perSecond;
      continue;
    }
    notes.add(ScoreNote(t, hand, finger, pitch(hand, finger), vel));
    final r = rnd.nextDouble();
    if (r < 0.12) {
      hand = 1 - hand;
      finger = rnd.nextInt(5);
    } else if (r < 0.25) {
      finger = rnd.nextInt(5);
    } else {
      if (finger + dir < 0 || finger + dir > 4) dir = -dir;
      finger += dir;
    }
    t += (0.8 + 0.4 * rnd.nextDouble()) / perSecond;
  }
  notes.sort((a, b) => a.t.compareTo(b.t));
  return notes;
}
