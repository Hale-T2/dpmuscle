import 'dart:math' as math;
import 'dart:typed_data';

import '../audio/audio_analyzer.dart';
import '../audio/force_model.dart';
import 'box_solver.dart';
import 'hand_fit.dart';
import 'hand_model.dart';
import 'note_tracker.dart';
import 'point_filter.dart';

/// One detected hand in one camera frame, straight from the tracker.
class HandObservation {
  HandObservation(this.img, this.world);

  /// 21 x (x, y, z): x and y normalised to the upright camera image, z relative depth.
  final Float64List img;

  /// 21 x (x, y, z) in metres, hand-centred.
  final Float64List world;
}

/// Everything known about one of the player's hands.
class TrackedHand {
  TrackedHand(HandModel model)
      : fitter = HandFitter(model),
        load = Float64List(model.muscles.length),
        shown = Float64List(model.muscles.length),
        forces = Float64List(5);

  final HandFitter fitter;
  final PointFilter _filter = PointFilter();

  /// Muscle loads for the current posture and key forces, 0..1 (share of each muscle's peak force).
  final Float64List load;

  /// The same, eased for display: quick to rise, slower to fade.
  final Float64List shown;

  /// Key force taken to be on each fingertip right now, newtons.
  final Float64List forces;

  double seenAt = -1e9;

  /// Whether this hand has the shape of a left hand (it is then fitted as the mirror image).
  bool mirrored = false;

  /// Landmarks in the camera picture (x, y in 0..1), for drawing over the preview.
  Float64List? image;
}

/// The whole chain for both hands: tracked landmarks and notes in, muscle loads out.
///
/// What it estimates: for the tracked finger posture, and for the force each
/// note needed at the fingertip, the muscle loads that balance gravity and the
/// key's push with the least total effort. That is what the task REQUIRES of
/// the muscles, not what a particular player's muscles are doing: tension and
/// co-contraction are invisible to it, and the hand is a generic adult hand.
class MuscleEngine {
  MuscleEngine(this.model, ForceModel forceModel, {double cameraLatency = 0})
      : hands = [TrackedHand(model), TrackedHand(model)],
        notes = NoteTracker(forceModel, cameraLatency: cameraLatency),
        _problem = MuscleProblem(model.solve.length, model.muscles.length),
        _pose = Pose(model);

  final HandModel model;

  /// [left, right].
  final List<TrackedHand> hands;
  final NoteTracker notes;

  /// Exchanges the left and right labels, for a camera whose picture is mirrored.
  bool swapHands = false;

  /// A stretched muscle's elastic pull counts for at most this share of its peak force.
  static const double passiveLimit = 0.05;

  /// A tracked hand whose bones are this far (radians, typical) from anything the model hand
  /// can do is not believed: the posture shown stays as it was.
  static const double worstFit = 0.45;

  /// Whether the hands' places in the picture come from a real camera looking at a real keyboard.
  /// If so, the program also works out where the keys are and uses that to name fingers.
  bool cameraPicture = true;

  /// Time of the newest camera frame, seconds.
  double frameTime = -1e9;

  /// Whether hand [side] (0 left, 1 right) was in the newest camera frames.
  bool isVisible(int side) => frameTime - hands[side].seenAt < 0.3;

  final MuscleProblem _problem;
  final Pose _pose;
  final Float64List _points = Float64List(63), _filtered = Float64List(63), _palm = Float64List(63);
  late final Float64List _before = Float64List(model.joints.length);

  /// Takes one camera frame's hands, captured at time [t] seconds.
  void addFrame(double t, List<HandObservation> observations) {
    frameTime = t;
    final used = <int>{};
    for (final o in observations) {
      toPalm(o.world, _palm);
      final shape = hands[0].fitter.chirality(_palm); // +1 right, -1 left, 0 too flat to tell
      int side;
      if (shape != 0) {
        side = ((shape > 0) != swapHands) ? 1 : 0;
      } else {
        // A flat hand: go by where each hand was last seen in the picture.
        side = -1;
        var best = 0.25;
        for (var s = 0; s < 2; s++) {
          final im = hands[s].image;
          if (im == null) continue;
          final d = math.sqrt(math.pow(o.img[0] - im[0], 2) + math.pow(o.img[1] - im[1], 2));
          if (d < best) {
            best = d;
            side = s;
          }
        }
        if (side < 0) side = used.contains(1) ? 0 : 1;
      }
      if (used.contains(side)) side = 1 - side;
      if (used.contains(side)) continue;
      used.add(side);
      final hand = hands[side];
      if (shape != 0) hand.mirrored = shape < 0;
      // A left hand is treated as the mirror image of a right one.
      _points.setAll(0, o.world);
      if (hand.mirrored) {
        for (var i = 0; i < 63; i += 3) {
          _points[i] = -_points[i];
        }
      }
      hand._filter.apply(_points, t, _filtered);
      toPalm(_filtered, _palm);
      _before.setAll(0, hand.fitter.q);
      hand.fitter.fit(_palm);
      hand.image = o.img;
      if (hand.fitter.lastError > worstFit) {
        // Not a shape a hand can take: keep the last good posture and do not look for keystrokes in it.
        hand.fitter.q.setAll(0, _before);
        hand._filter.reset();
        continue;
      }
      notes.addHand(t, side, Float64List.fromList(_points), hand.fitter.curlSign, cameraPicture ? o.img : null);
      hand.seenAt = t;
    }
    for (final hand in hands) {
      if (t - hand.seenAt > 0.3) {
        hand.fitter.relax();
        hand._filter.reset();
      }
    }
  }

  void addNote(NoteOnset onset) => notes.addNote(onset);
  void noteOff(int key, double t) => notes.noteOff(key, t);

  /// Matches the notes whose camera frames have arrived; returns the new ones.
  List<NoteEvent> matchNotes(double now) => notes.update(now);

  /// Works out the muscle loads of both hands for time [now]. [dt] is the time
  /// since the previous call and sets how fast the displayed values follow.
  void solve(double now, double dt) {
    final forces = notes.tipForces(now);
    final rise = 1 - math.exp(-dt / 0.02), fall = 1 - math.exp(-dt / 0.12);
    for (var s = 0; s < 2; s++) {
      final hand = hands[s];
      hand.forces.setAll(0, forces[s]);
      model.problem(hand.fitter.q, forces[s], pose: _pose, into: _problem, passiveLimit: passiveLimit);
      final u = solveBox(_problem.a, _problem.rows, _problem.n, _problem.y, _problem.upper, model.effort);
      for (var i = 0; i < u.length; i++) {
        hand.load[i] = u[i];
        hand.shown[i] += (u[i] > hand.shown[i] ? rise : fall) * (u[i] - hand.shown[i]);
      }
    }
  }

  /// Highest displayed load in each muscle group of hand [side] (0 left, 1 right).
  List<double> groupLevels(int side, {bool eased = true}) {
    final v = eased ? hands[side].shown : hands[side].load;
    return [
      for (final members in model.groupMembers) members.fold<double>(0, (m, i) => math.max(m, v[i])),
    ];
  }

  /// The [count] most loaded muscles of hand [side], as (name, load).
  List<(String, double)> strongest(int side, int count, {bool eased = true}) {
    final v = eased ? hands[side].shown : hands[side].load;
    final order = List<int>.generate(v.length, (i) => i)..sort((a, b) => v[b].compareTo(v[a]));
    return [for (final i in order.take(count)) (model.muscles[i].name, v[i])];
  }
}

/// 0..1 position on the colour scale for a load: below 1% counts as rest, and
/// the scale is stretched so that light work stays visible.
double loadLevel(double load, double fullScale) {
  final x = (load - 0.01) / (fullScale - 0.01);
  return x <= 0 ? 0 : (x >= 1 ? 1 : math.pow(x, 0.6).toDouble());
}

/// A plain name for a muscle of the model, e.g. FDP3 -> "middle deep flexor".
String muscleLabel(String name) {
  const fingers = {'2': 'index', '3': 'middle', '4': 'ring', '5': 'little'};
  const kinds = {
    'FDS': 'surface flexor',
    'FDP': 'deep flexor',
    'EDC': 'extensor',
    'RI': 'interosseous (thumb side)',
    'UI_UB': 'interosseous (far side)',
    'LU_RB': 'lumbrical',
  };
  const whole = {
    'ECRL': 'wrist extensor (long, thumb side)',
    'ECRB': 'wrist extensor (short, thumb side)',
    'ECU': 'wrist extensor (little-finger side)',
    'FCR': 'wrist flexor (thumb side)',
    'FCU': 'wrist flexor (little-finger side)',
    'PL': 'palmaris longus',
    'PT': 'forearm pronator (round)',
    'PQ': 'forearm pronator (square)',
    'EDM': 'little-finger extensor',
    'EIP': 'index extensor (own)',
    'EPL': 'thumb extensor (long)',
    'EPB': 'thumb extensor (short)',
    'FPL': 'thumb flexor (long)',
    'APL': 'thumb abductor (long)',
    'OP': 'thumb opposer',
  };
  final known = whole[name];
  if (known != null) return known;
  final digit = name.substring(name.length - 1);
  final stem = name.substring(0, name.length - 1);
  final finger = fingers[digit], kind = kinds[stem];
  return finger != null && kind != null ? '$finger $kind' : name;
}
