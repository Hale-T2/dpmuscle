// Checks that need no tablet, camera, piano or screen. Run from the project root:
//
//   dart tool/selftest.dart
//
// Two kinds of check:
//  * against MuJoCo: test_data/reference.json holds numbers computed by MuJoCo
//    from the MyoSuite model (tool/export/export_myohand.py). The Dart code
//    must reproduce them.
//  * in simulation: a made-up player (the hand model driving its own fingers)
//    and a made-up piano are run through the whole chain.
//
//  * as on the tablet: the first run on a Galaxy Tab S9 FE showed hand tracking
//    at 7 to 12 results a second, not 30, and no note reached a finger. The
//    last group of checks runs the chain with the tracker that slow, the
//    results arriving late, and the hands over a real keyboard layout seen by
//    a camera.
//
// Passing means the arithmetic is right and the pieces fit together. It says
// nothing about how well a real camera tracks real hands, or how close the
// estimates are to a real player's muscles.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../lib/audio/audio_analyzer.dart';
import '../lib/audio/force_model.dart';
import '../lib/audio/synth_piano.dart';
import '../lib/muscle/box_solver.dart';
import '../lib/muscle/hand_fit.dart';
import '../lib/muscle/hand_model.dart';
import '../lib/muscle/keyboard_map.dart';
import '../lib/muscle/muscle_engine.dart';
import '../lib/muscle/synthetic_player.dart';

int _passed = 0, _failed = 0;

void check(String name, bool ok, [String detail = '']) {
  ok ? _passed++ : _failed++;
  stdout.writeln("  ${ok ? 'ok  ' : 'FAIL'}  $name${detail.isEmpty ? '' : '   $detail'}");
}

Float64List _list(Object? v) => Float64List.fromList([for (final e in v! as List<Object?>) (e! as num).toDouble()]);

double _maxDiff(List<double> a, List<double> b) {
  var m = 0.0;
  for (var i = 0; i < a.length; i++) {
    m = math.max(m, (a[i] - b[i]).abs());
  }
  return m;
}

String _pct(double v, [int digits = 1]) => '${(v * 100).toStringAsFixed(digits)}%';
String _e(double v) => v.toStringAsExponential(1);

const _thumbMuscles = {'OP', 'FPL', 'EPB', 'EPL', 'APL'};
bool _belongs(String muscle, int finger) =>
    finger == 0 ? _thumbMuscles.contains(muscle) : muscle.endsWith('${finger + 1}');

class _Run {
  int notes = 0, ok = 0, wrong = 0, unmatched = 0, heard = 0, sideWrong = 0;
  final List<double> errors = [], forceRatio = [];
  double lag = 0;
  final Map<int, (double, Float64List)> peaks = {};
}

/// Plays the demo score through tracking, note matching and the muscle estimate.
_Run runPlayer(HandModel model, int fps, double noise, {double seconds = 24, bool useAudio = false}) {
  final score = demoScore(start: 1.0, length: seconds - 2);
  final player = SyntheticPlayer(model, score, noise: noise);
  ForceModel force;
  SynthPiano? piano;
  AudioAnalyzer? analyzer;
  if (useAudio) {
    force = ForceModel();
    piano = SynthPiano();
    analyzer = AudioAnalyzer(sampleRate: 48000);
    for (final n in score) {
      piano.add(SynthNote(n.t, n.key, ForceModel.midiHammerSpeed(n.velocity)));
    }
    // Two-point calibration, as a user would do it: one soft and one loud note.
    final cal = SynthPiano(seed: 5)
      ..add(SynthNote(0.5, 60, ForceModel.softHammerSpeed))
      ..add(SynthNote(1.5, 60, ForceModel.loudHammerSpeed));
    final ca = AudioAnalyzer(sampleRate: 48000);
    final heard = <NoteOnset>[];
    for (var pos = 0; pos < 48000 * 3; pos += 960) {
      heard.addAll(ca.addSamples(cal.render(pos / 48000, 960), pos / 48000));
    }
    force.softDb = heard[0].levelDb;
    force.loudDb = heard[1].levelDb;
  } else {
    force = ForceModel.midi();
  }
  final engine = MuscleEngine(model, force)..cameraPicture = false; // the flat test picture shows no keyboard
  final rest = [Float64List(model.muscles.length), Float64List(model.muscles.length)];
  engine.solve(0, 1);
  for (var s = 0; s < 2; s++) {
    rest[s].setAll(0, engine.hands[s].load);
  }
  final run = _Run()..notes = score.length;
  var prev = 0.0;
  var audioPos = 0;
  for (var n = 0; n / fps < seconds; n++) {
    final t = n / fps;
    final obs = [player.observe(1, t), player.observe(0, t)];
    final palm = Float64List(63);
    for (var k = 0; k < 2; k++) {
      toPalm(obs[k].world, palm);
      final shape = engine.hands[0].fitter.chirality(palm);
      if (shape != (k == 0 ? 1 : -1)) run.sideWrong++;
    }
    engine.addFrame(t, obs);
    if (t > 0.5) {
      for (var s = 0; s < 2; s++) {
        final truth = player.angles(s, t), got = engine.hands[s].fitter.q;
        for (var j = HandModel.wristJoints; j < got.length; j++) {
          run.errors.add((got[j] - truth[j]).abs() * 180 / math.pi);
        }
      }
    }
    if (useAudio) {
      final want = (t * 48000).floor();
      while (audioPos + 960 <= want) {
        for (final o in analyzer!.addSamples(piano!.render(audioPos / 48000, 960), audioPos / 48000)) {
          engine.addNote(o);
        }
        audioPos += 960;
      }
    } else {
      player.onsetsBetween(prev, t).forEach(engine.addNote);
      for (final r in player.releasesBetween(prev, t)) {
        engine.noteOff(r.$1, r.$2);
      }
    }
    for (final e in engine.matchNotes(t)) {
      run.heard++;
      final near = [
        for (final s in score)
          if ((s.t - e.t).abs() < 0.03) s,
      ];
      if (e.finger < 0 || near.isEmpty) {
        run.unmatched++;
        continue;
      }
      final hit = [
        for (final s in near)
          if (s.hand == e.hand && s.finger == e.finger) s,
      ];
      hit.isNotEmpty ? run.ok++ : run.wrong++;
      if (hit.isNotEmpty && e.force != null) {
        final vh = ForceModel.midiHammerSpeed(hit.first.velocity);
        final vKey = vh / ForceModel.actionRatio;
        final trueForce = ForceModel.downWeight + ForceModel.effectiveMass * vKey * vKey / (2 * ForceModel.keyTravel);
        run.forceRatio.add(e.force! / trueForce);
      }
    }
    if (n.isEven) {
      engine.solve(t, 2 / fps);
      for (var s = 0; s < 2; s++) {
        final f = engine.hands[s].forces;
        final total = f.reduce((a, b) => a + b);
        for (var k = 0; k < 5; k++) {
          if (f[k] > 0.5 && total - f[k] < 0.3 * f[k] && f[k] > (run.peaks[s * 5 + k]?.$1 ?? 0)) {
            final gainOverRest = Float64List(model.muscles.length);
            for (var i = 0; i < gainOverRest.length; i++) {
              gainOverRest[i] = engine.hands[s].load[i] - rest[s][i];
            }
            run.peaks[s * 5 + k] = (f[k], gainOverRest);
          }
        }
      }
    }
    prev = t;
  }
  run.lag = engine.notes.lag;
  return run;
}

class _Tablet {
  int notes = 0, ok = 0, wrong = 0, unmatched = 0, placed = 0, foundAfter = -1;
  double results = 0;
}

/// The chain as it runs on the tablet: the camera delivers 30 frames a second, the tracker takes
/// [inferMs] for one frame and skips the frames that arrive while it is busy, every result reaches
/// the engine when it is ready (stamped with the time its frame was taken), sound arrives 40 ms
/// late, and the screen asks for matches 30 times a second. With [mic], keys struck within 40 ms
/// of each other are heard as one sound of one pitch, as a microphone hears a chord.
_Tablet runTablet(
  HandModel model, {
  required double inferMs,
  required double noise,
  required List<ScoreNote> score,
  bool mic = false,
  KeyboardScene? scene,
  bool places = true,
  int seed = 1,
}) {
  final seconds = score.last.t + 1.5;
  final player = SyntheticPlayer(model, score, noise: noise, scene: scene);
  final engine = MuscleEngine(model, ForceModel.midi())..cameraPicture = scene != null && places;
  final rnd = math.Random(seed);
  final out = _Tablet()..notes = score.length;
  final credited = <int>{};
  final groups = <List<int>>[];
  for (var i = 0; i < score.length; i++) {
    if (mic && groups.isNotEmpty && score[i].t - score[groups.last.first].t <= 0.04) {
      groups.last.add(i);
    } else {
      groups.add([i]);
    }
  }
  final heardAt = [for (final g in groups) score[g.first].t + 0.006 * (2 * rnd.nextDouble() - 1)];
  var nextCamera = 0.0, nextTick = 0.0, captured = 0.0;
  double? busyUntil;
  var next = 0, results = 0;
  for (var now = 0.0; now < seconds; now += 0.001) {
    if (busyUntil != null && now >= busyUntil) {
      engine.addFrame(captured, [player.observe(1, captured), player.observe(0, captured)]);
      results++;
      busyUntil = null;
    }
    if (now >= nextCamera) {
      if (busyUntil == null) {
        captured = nextCamera;
        busyUntil = now + (inferMs + 15 * (2 * rnd.nextDouble() - 1)) / 1000;
      }
      nextCamera += 1 / 30;
    }
    while (next < groups.length && now >= score[groups[next].first].t + 0.04) {
      final g = groups[next];
      final n = score[g.first];
      if (mic) {
        var energy = 0.0;
        for (final i in g) {
          energy += math.pow(10, ForceModel.midiLevelDb(score[i].velocity) / 10);
        }
        engine.addNote(NoteOnset(heardAt[next], 10 * math.log(energy) / math.ln10, n.key, 1, double.nan));
      } else {
        engine.addNote(NoteOnset.midi(heardAt[next], n.key, n.velocity));
      }
      next++;
    }
    if (now >= nextTick) {
      nextTick += 1 / 30;
      for (final e in engine.matchNotes(now)) {
        final near = <int>[
          for (var i = 0; i < score.length; i++)
            if ((score[i].t - e.t).abs() < 0.05) i,
        ];
        if (e.finger < 0 || near.isEmpty) {
          out.unmatched++;
          continue;
        }
        final hit = [
          for (final i in near)
            if (score[i].hand == e.hand && score[i].finger == e.finger && !credited.contains(i)) i,
        ];
        if (hit.isNotEmpty) {
          credited.add(hit.first);
          out.ok++;
        } else {
          out.wrong++;
        }
      }
      if (engine.notes.keyboard.known && out.foundAfter < 0) out.foundAfter = next;
    }
  }
  out.placed = engine.notes.placed;
  out.results = results / seconds;
  return out;
}

double _median(List<double> v) => (List<double>.of(v)..sort())[v.length ~/ 2];
double _quantile(List<double> v, double q) => (List<double>.of(v)..sort())[((v.length - 1) * q).round()];

int runAll() {
  _passed = 0;
  _failed = 0;
  final model = HandModel.fromJson(File('assets/muscle/myohand.json').readAsStringSync());
  final ref = jsonDecode(File('test_data/reference.json').readAsStringSync()) as Map<String, Object?>;
  final nq = model.nq, nm = model.muscles.length, rows = model.solve.length;
  final names = [for (final m in model.muscles) m.name];
  stdout.writeln('Model: ${model.source}');

  stdout.writeln('\nThe table');
  check('23 joints, 28 bodies, 39 muscles, 18 balanced joints',
      nq == 23 && model.bodies.length == 28 && nm == 39 && rows == 18);
  check(
      'six muscle groups cover every muscle except the two forearm rotators',
      model.groups.length == 6 && model.groupMembers.fold<int>(0, (a, g) => a + g.length) == 37,
      '${model.groupMembers.fold<int>(0, (a, g) => a + g.length)} grouped');
  check(
      'fitted muscle geometry is close to MuJoCo (stored with the table)',
      model.fit['moment_arm_rms_mm']! < 0.1 && model.fit['load_p95_playing']! < 0.005,
      'moment arms RMS ${model.fit['moment_arm_rms_mm']} mm; loads 95% within ${_pct(model.fit['load_p95_playing']!, 2)}, '
          'worst ${_pct(model.fit['load_worst_playing']!)} of peak force');

  stdout.writeln('\nSkeleton against MuJoCo');
  final pose = Pose(model);
  var eLm = 0.0, eGrav = 0.0, eJac = 0.0;
  for (final c in (ref['fk']! as List<Object?>).cast<Map<String, Object?>>()) {
    final q = _list(c['q']);
    model.forward(q, pose);
    final lm = Float64List(63);
    model.landmarkPoints(pose, lm);
    eLm = math.max(eLm, _maxDiff(lm, _list(c['landmarks'])));
    final tau = Float64List(nq);
    model.gravityTorque(pose, tau);
    eGrav = math.max(eGrav, _maxDiff(tau, _list(c['gravity'])));
    final lift = Float64List(nq);
    final tips = (c['tip_jac_z']! as List<Object?>);
    for (var k = 0; k < 5; k++) {
      model.tipLift(pose, k, lift);
      eJac = math.max(eJac, _maxDiff(lift, _list(tips[k])));
    }
  }
  check('landmark positions for 12 random poses, wrist included', eLm < 1e-8, 'worst ${_e(eLm)} m');
  check('gravity torque at every joint', eGrav < 1e-8, 'worst ${_e(eGrav)} N m');
  check('fingertip lift per radian of every joint', eJac < 1e-8, 'worst ${_e(eJac)} m');

  stdout.writeln('\nMuscles against MuJoCo');
  var eForce = 0.0;
  for (final c in (ref['strength']! as List<Object?>).cast<Map<String, Object?>>()) {
    final length = _list(c['length']), active = _list(c['active']), passive = _list(c['passive']);
    final reach = Float64List(nm);
    for (var i = 0; i < nm; i++) {
      final p = model.muscleStrength(model.muscles[i], length[i], reach, i);
      eForce = math.max(eForce, math.max((p - passive[i]).abs(), (reach[i] * model.muscles[i].f0 - active[i]).abs()));
    }
  }
  check('muscle strength curve (active and passive force)', eForce < 1e-6, 'worst ${_e(eForce)} N');
  var ePoly = 0.0, worstArm = 0.0, sumSq = 0.0;
  var count = 0;
  final ri2 = names.indexOf('RI2');
  for (final c in (ref['surrogate']! as List<Object?>).cast<Map<String, Object?>>()) {
    final q = _list(c['q']);
    final length = Float64List(nm), mom = Float64List(nm * rows);
    model.muscleGeometry(q, length, mom);
    ePoly = math.max(ePoly, math.max(_maxDiff(length, _list(c['length'])), _maxDiff(mom, _list(c['moment']))));
    final exact = _list(c['mujoco_moment']);
    for (var i = 0; i < nm; i++) {
      if (i == ri2) continue; // fitted on one side of its jump only, see the exporter
      for (var r = 0; r < rows; r++) {
        final d = (mom[i * rows + r] - exact[i * rows + r]).abs();
        worstArm = math.max(worstArm, d);
        sumSq += d * d;
        count++;
      }
    }
  }
  check('polynomials evaluated as in the exporter', ePoly < 1e-9, 'worst ${_e(ePoly)}');
  check(
      'moment arms within 3 mm of MuJoCo at 10 random poses, typically within 0.1 mm',
      worstArm < 3e-3 && math.sqrt(sumSq / count) < 1e-4,
      'RMS ${(math.sqrt(sumSq / count) * 1000).toStringAsFixed(3)} mm, worst ${(worstArm * 1000).toStringAsFixed(2)} mm');

  stdout.writeln('\nLeast-effort solver');
  var eSolve = 0.0, eKkt = 0.0, eSetup = 0.0, eLoad = 0.0, sumExact = 0.0, worstExact = 0.0;
  final solveCases = (ref['solve']! as List<Object?>).cast<Map<String, Object?>>();
  final timer = Stopwatch()..start();
  for (final c in solveCases) {
    final a = _list(c['A']), y = _list(c['y']), upper = _list(c['upper']), want = _list(c['load']);
    final violation = <double>[];
    final u = solveBox(a, rows, nm, y, upper, model.effort, violation: violation);
    eSolve = math.max(eSolve, _maxDiff(u, want));
    eKkt = math.max(eKkt, violation.first);
    final prob = model.problem(_list(c['q']), _list(c['forces']));
    eSetup =
        math.max(eSetup, math.max(_maxDiff(prob.a, a), math.max(_maxDiff(prob.y, y), _maxDiff(prob.upper, upper))));
    final mine = solveBox(prob.a, rows, nm, prob.y, prob.upper, model.effort);
    eLoad = math.max(eLoad, _maxDiff(mine, want));
    final exact = _list(c['mujoco_load']);
    for (var i = 0; i < nm; i++) {
      final d = (mine[i] - exact[i]).abs();
      sumExact += d;
      worstExact = math.max(worstExact, d);
    }
  }
  timer.stop();
  check('finds the exact optimum (optimality conditions hold)', eKkt < 1e-9, 'worst breach ${_e(eKkt)}');
  check('same answer as the reference solver on 60 cases', eSolve < 1e-7, 'worst difference ${_e(eSolve)}');
  check('the muscle problem is set up as in the exporter', eSetup < 1e-7, 'worst difference ${_e(eSetup)}');
  check('posture and key forces in, same loads out', eLoad < 1e-6, 'worst difference ${_e(eLoad)}');
  check(
      'loads agree with MuJoCo\'s exact geometry: within 0.2% of peak force on average, 8% at worst',
      sumExact / (solveCases.length * nm) < 0.002 && worstExact < 0.08,
      'average ${_pct(sumExact / (solveCases.length * nm), 3)}, worst ${_pct(worstExact)}');
  stdout.writeln(
      '        (${(timer.elapsedMicroseconds / solveCases.length / 2000).toStringAsFixed(2)} ms per solve on this computer)');

  stdout.writeln('\nFitting the model\'s fingers to landmarks');
  final fitter = HandFitter(model);
  var eFit = 0.0, eBig = 0.0;
  for (final c in (ref['fit']! as List<Object?>).cast<Map<String, Object?>>()) {
    final truth = _list(c['q']), palm = _list(c['palm']);
    for (final scale in const [1.0, 1.25]) {
      final scaled = Float64List.fromList([for (final v in palm) v * scale]);
      fitter.q.setAll(0, model.restAngles());
      for (var k = 0; k < 4; k++) {
        fitter.fit(scaled);
      }
      final err = _maxDiff(fitter.q, truth) * 180 / math.pi;
      scale == 1.0 ? eFit = math.max(eFit, err) : eBig = math.max(eBig, err);
    }
  }
  check('recovers 15 finger poses from MuJoCo\'s landmarks', eFit < 0.5,
      'worst joint error ${eFit.toStringAsFixed(2)} deg');
  check('a hand a quarter larger gives the same angles', eBig < 0.5, 'worst ${eBig.toStringAsFixed(2)} deg');
  final own = fitter.palmLandmarks(model.restAngles());
  final mirrored = Float64List.fromList(own);
  final world = Float64List(63);
  for (var i = 0; i < 63; i += 3) {
    world[i] = -own[i];
    world[i + 1] = own[i + 1];
    world[i + 2] = own[i + 2];
  }
  toPalm(world, mirrored);
  final flat = Float64List.fromList(own);
  for (var i = 2; i < 63; i += 3) {
    flat[i] = 0;
  }
  check('the model hand reads as a right hand, its mirror image as a left hand',
      fitter.chirality(own) == 1 && fitter.chirality(mirrored) == -1);
  check('a perfectly flat hand is reported as undecidable, not guessed', fitter.chirality(flat) == 0);
  check('finger curl has the sign MuJoCo gave', fitter.curlSign == (ref['curl_sign']! as num).toDouble());

  stdout.writeln('\nMuscle estimate');
  final restQ = model.restAngles();
  Float64List loads(List<double> forces) {
    final p = model.problem(restQ, Float64List.fromList(forces));
    return solveBox(p.a, rows, nm, p.y, p.upper, model.effort);
  }

  final rest = loads([0, 0, 0, 0, 0]);
  final restMax = rest.reduce(math.max);
  check('at rest every muscle carries under 5% of its peak force', restMax < 0.05, 'highest ${_pct(restMax)}');
  double of(String n) => rest[names.indexOf(n)];
  check('holding the hand level is done by wrist extensors, not flexors',
      math.max(of('ECRB'), math.max(of('ECU'), of('ECRL'))) > math.max(of('FCR'), of('FCU')));
  for (var finger = 0; finger < 5; finger++) {
    final totals = <double>[];
    late Float64List six;
    for (final f in const [1.0, 3.0, 6.0]) {
      final forces = List<double>.filled(5, 0)..[finger] = f;
      six = loads(forces);
      totals.add(six.reduce((a, b) => a + b));
    }
    check(
        '${kFingerNames[finger]}: more key force asks for more muscle work',
        totals[0] < totals[1] && totals[1] < totals[2],
        'total load ${totals.map((v) => v.toStringAsFixed(2)).join(' < ')}');
    var top = 0;
    for (var i = 1; i < nm; i++) {
      if (six[i] - rest[i] > six[top] - rest[top]) top = i;
    }
    check('${kFingerNames[finger]}: the muscle that gains most belongs to that finger', _belongs(names[top], finger),
        names[top]);
  }
  final hard = loads([0, 6, 0, 0, 0]);
  check('a 6 N key force stays well inside the muscles\' strength', hard.reduce(math.max) < 0.6,
      'highest ${_pct(hard.reduce(math.max), 0)}');

  stdout.writeln('\nForce model (same numbers as dptutor)');
  check('MIDI velocity 20 is a hammer speed of 0.5 m/s', (ForceModel.midiHammerSpeed(20) - 0.5).abs() < 1e-9);
  check('MIDI velocity 110 is a hammer speed of 4 m/s', (ForceModel.midiHammerSpeed(110) - 4).abs() < 1e-9);
  final midiForce = ForceModel.midi().keyForce(ForceModel.midiLevelDb(110))!;
  check('4 m/s needs an average key force of 10.15 N', (midiForce - 10.15).abs() < 1e-6,
      '${midiForce.toStringAsFixed(2)} N');
  check('an uncalibrated microphone gives no force unless a rough reference is set',
      ForceModel().keyForce(-30) == null && ForceModel(fallbackReferenceDb: -36).keyForce(-30) != null);

  stdout.writeln('\nListening (made-up piano)');
  const plan = [
    (0.6, 60, 0.5),
    (1.1, 64, 1.0),
    (1.6, 67, 2.0),
    (2.1, 72, 4.0),
    (2.6, 48, 2.0),
    (2.75, 55, 2.0),
    (2.9, 79, 1.0)
  ];
  List<NoteOnset> listen(double gainDb) {
    final piano = SynthPiano();
    for (final p in plan) {
      piano.add(SynthNote(p.$1, p.$2, p.$3));
    }
    final an = AudioAnalyzer(sampleRate: 48000, gainDb: gainDb);
    final heard = <NoteOnset>[];
    for (var pos = 0; pos < 48000 * 4; pos += 960) {
      heard.addAll(an.addSamples(piano.render(pos / 48000, 960), pos / 48000));
    }
    return heard;
  }

  final heard = listen(0);
  check('hears every note once', heard.length == plan.length, '${heard.length} of ${plan.length}');
  if (heard.length == plan.length) {
    var worstMs = 0.0;
    for (var i = 0; i < plan.length; i++) {
      worstMs = math.max(worstMs, (heard[i].t - plan[i].$1).abs() * 1000);
    }
    check('note times right to within 8 ms', worstMs < 8, 'worst ${worstMs.toStringAsFixed(1)} ms');
    check('pitches right', [for (final h in heard) h.midi].join(',') == [for (final p in plan) p.$2].join(','));
    final step = heard[3].levelDb - heard[0].levelDb;
    check(
        'eight times the hammer speed reads 18 dB louder', (step - 18.06).abs() < 1.5, '${step.toStringAsFixed(1)} dB');
    final loud = listen(12);
    var worstDb = 9.0;
    if (loud.length == plan.length) {
      worstDb = 0;
      for (var i = 0; i < plan.length; i++) {
        worstDb = math.max(worstDb, (loud[i].levelDb - heard[i].levelDb).abs());
      }
    }
    check('digital gain does not change the reported loudness', worstDb < 0.3);
  }

  stdout.writeln('\nWhole chain with the made-up player (MIDI-style notes)');
  var r = runPlayer(model, 60, 0);
  check(
      'no tracking noise, 60 frames/s: every note goes to the right finger', r.ok == r.notes, '${r.ok} of ${r.notes}');
  check('no tracking noise: finger angles followed to within 15 degrees while playing', r.errors.reduce(math.max) < 15,
      'median ${_median(r.errors).toStringAsFixed(1)}, worst ${r.errors.reduce(math.max).toStringAsFixed(1)} deg');
  check('left and right never confused', r.sideWrong == 0);
  for (final fps in const [30, 60, 120]) {
    r = runPlayer(model, fps, 0.0008);
    check('0.8 mm tracking noise, $fps frames/s: at least 95% of notes to the right finger',
        r.ok >= 0.95 * r.notes && r.unmatched == 0, '${r.ok} of ${r.notes}, delay ${(r.lag * 1000).round()} ms');
    if (fps == 60) {
      check('0.8 mm noise: typical finger-angle error under 2 degrees', _median(r.errors) < 2,
          'median ${_median(r.errors).toStringAsFixed(1)}, 95% under ${_quantile(r.errors, 0.95).toStringAsFixed(1)} deg');
      var worstRatio = 0.0;
      for (final v in r.forceRatio) {
        worstRatio = math.max(worstRatio, (v - 1).abs());
      }
      check('forces match the notes played', worstRatio < 1e-6);
      var mine = 0;
      r.peaks.forEach((key, peak) {
        var top = 0;
        for (var i = 1; i < nm; i++) {
          if (peak.$2[i] > peak.$2[top]) top = i;
        }
        if (_belongs(names[top], key % 5)) mine++;
      });
      check('while playing, the muscle that gains most belongs to the striking finger for all ten fingers',
          mine == 10 && r.peaks.length == 10, '$mine of ${r.peaks.length}');
    }
  }
  r = runPlayer(model, 60, 0.002);
  check('2 mm tracking noise, 60 frames/s: still at least 75% right (shown for information)', r.ok >= 0.75 * r.notes,
      '${r.ok} of ${r.notes}');

  stdout.writeln('\nWhole chain with the made-up piano heard through the microphone path');
  r = runPlayer(model, 60, 0.0008, useAudio: true);
  check('at least 90% of notes go to the right finger', r.ok >= 0.90 * r.notes, '${r.ok} of ${r.notes}');
  final extra = r.heard - r.notes;
  check('few phantom notes (a second finger wrongly added to a note): under 5%', extra >= 0 && extra <= 0.05 * r.notes,
      '$extra extra on ${r.notes} notes');
  if (r.forceRatio.isNotEmpty) {
    final fe = r.forceRatio;
    final within = fe.where((v) => v > 0.5 && v < 2.0).length / fe.length;
    stdout.writeln('        force ratio (estimated / true): median ${_median(fe).toStringAsFixed(2)}, '
        'range ${fe.reduce(math.min).toStringAsFixed(2)} to ${fe.reduce(math.max).toStringAsFixed(2)}');
    check('forces from loudness: typical note within 15% of the true force', (_median(fe) - 1).abs() < 0.15);
    check('forces from loudness: 19 notes in 20 within a factor of two', within >= 0.95, _pct(within, 0));
  }

  stdout.writeln('\nAs on the tablet: slow tracking, late results');
  final demo = demoScore(start: 1.0, length: 40);
  var t = runTablet(model, inferMs: 100, noise: 0.0008, score: demo);
  check('tracker at about 8 results a second: at least 85% of notes to the right finger (it was none)',
      t.results < 10 && t.ok >= 0.85 * t.notes, '${t.ok} of ${t.notes} at ${t.results.toStringAsFixed(1)} results/s');
  check('and under 5% to a wrong finger', t.wrong <= 0.05 * t.notes, '${t.wrong}');
  t = runTablet(model, inferMs: 100, noise: 0.0008, score: demo, mic: true);
  check('the same through the microphone path, chords heard as one sound: at least 85%', t.ok >= 0.85 * t.notes,
      '${t.ok} of ${t.notes}');
  t = runTablet(model, inferMs: 160, noise: 0.0008, score: demo);
  check('tracker at under 6 results a second: still at least 70%', t.results < 6.5 && t.ok >= 0.70 * t.notes,
      '${t.ok} of ${t.notes} at ${t.results.toStringAsFixed(1)} results/s');
  t = runTablet(model, inferMs: 20, noise: 0.0008, score: demo);
  check('tracker at full speed with late, uneven delivery: at least 95%', t.ok >= 0.95 * t.notes,
      '${t.ok} of ${t.notes} at ${t.results.toStringAsFixed(1)} results/s');

  stdout.writeln('\nFinding the keys in the picture');
  check('middle C to the C above is seven white keys (165.2 mm)',
      (Keys.position(72) - Keys.position(60) - 0.1652).abs() < 1e-9 && Keys.isBlack(61) && !Keys.isBlack(64));
  for (final (name, scene) in [
    ('camera at the bass end', KeyboardScene.fromTheBassEnd),
    ('camera on the music stand', KeyboardScene.fromTheMusicStand),
  ]) {
    // two made-up performances that move over the keyboard, MIDI and microphone
    var notes = 0, with_ = 0, without = 0, wrong = 0, worstFound = 0, placed = 0;
    for (final seed in const [3, 8]) {
      final score = wanderingScore(perSecond: 5, length: 60, seed: seed);
      for (final mic in const [false, true]) {
        final a = runTablet(model, inferMs: 100, noise: 0.002, score: score, mic: mic, scene: scene, seed: seed);
        final b = runTablet(model,
            inferMs: 100, noise: 0.002, score: score, mic: mic, scene: scene, seed: seed, places: false);
        notes += a.notes;
        with_ += a.ok;
        without += b.ok;
        wrong += a.wrong;
        placed += a.placed;
        worstFound = math.max(worstFound, a.foundAfter < 0 ? 9999 : a.foundAfter);
      }
    }
    check('$name: the keys are found within 45 notes of a piece that moves about', worstFound <= 45,
        worstFound == 9999 ? 'not found' : 'at most $worstFound notes');
    check(
        '$name, 8 results a second and 2 mm noise: knowing the keys gives clearly more right fingers',
        with_ >= without + 0.10 * notes,
        '${_pct(with_ / notes, 0)} against ${_pct(without / notes, 0)} of $notes notes');
    check('$name: under 22% of notes to a wrong finger there', wrong <= 0.22 * notes,
        '${_pct(wrong / notes, 0)}; ${_pct(placed / notes, 0)} of notes placed by the key alone');
  }
  // The flat test picture and the app's Demo have no keyboard in them: nothing must be "found".
  final flatEngine = MuscleEngine(model, ForceModel.midi())..cameraPicture = false;
  final flatPlayer = SyntheticPlayer(model, demo);
  for (var k = 0; k < 400; k++) {
    final time = k / 30;
    flatEngine.addFrame(time, [flatPlayer.observe(1, time), flatPlayer.observe(0, time)]);
    flatPlayer.onsetsBetween(time - 1 / 30, time).forEach(flatEngine.addNote);
    flatEngine.matchNotes(time);
  }
  check('without a camera picture no keyboard is looked for',
      !flatEngine.notes.keyboard.known && flatEngine.notes.keyboard.notes == 0);

  stdout.writeln('\nWhat the first run on the tablet showed up');
  // 1. An uncalibrated microphone close to an upright piano read up to 57.8 N.
  final rough = ForceModel(fallbackReferenceDb: -24);
  final levels = [
    for (var i = 0; i < 60; i++) -34.0 + 24 * ((i * 37) % 60) / 59
  ]; // -34 .. -10 dB, as heard on the tablet
  var highest = 0.0;
  for (final l in levels) {
    rough.hear(l);
    highest = math.max(highest, rough.keyForce(l)!);
  }
  final ceiling = ForceModel.downWeight +
      ForceModel.effectiveMass *
          math.pow(ForceModel.maxHammerSpeed / ForceModel.actionRatio, 2) /
          (2 * ForceModel.keyTravel);
  final loudest = rough.hammerSpeed(-10)!, typical = rough.hammerSpeed(-22)!;
  check('uncalibrated microphone: no force above the ceiling of ${ceiling.toStringAsFixed(0)} N',
      highest <= ceiling + 1e-9, 'highest ${highest.toStringAsFixed(1)} N');
  check(
      'uncalibrated microphone: the loudest notes read as loud, a middling one as middling',
      loudest > 3.2 && loudest < 5.5 && typical > 0.7 && typical < 2.3,
      'loudest ${ForceModel.dynamic(loudest)} ${rough.keyForce(-10)!.toStringAsFixed(1)} N, '
          'middling ${ForceModel.dynamic(typical)} ${rough.keyForce(-22)!.toStringAsFixed(1)} N');
  final calibrated = ForceModel(fallbackReferenceDb: -24)
    ..softDb = -40
    ..loudDb = -22;
  final before = calibrated.keyForce(-30);
  for (final l in levels) {
    calibrated.hear(l);
  }
  check('a calibrated microphone is left alone', calibrated.keyForce(-30) == before);
  // 2. A clawed finger posture alone lit an arm up at 40 to 50%.
  final claw = model.restAngles();
  for (final (i, j) in model.joints.indexed) {
    if (j.name.startsWith('mcp') && j.name.endsWith('flexion')) claw[i] = 0;
    if (j.name.startsWith('pm')) claw[i] = j.hi;
    if (j.name.startsWith('md')) claw[i] = 1.40;
  }
  double worstLoad(double limit) {
    final p = model.problem(claw, Float64List(5), passiveLimit: limit);
    return solveBox(p.a, p.rows, nm, p.y, p.upper, model.effort).reduce(math.max);
  }

  check('a clawed posture with no key pressed: under 8% load (it was ${_pct(worstLoad(double.infinity), 0)})',
      worstLoad(MuscleEngine.passiveLimit) < 0.08, 'now ${_pct(worstLoad(MuscleEngine.passiveLimit), 0)}');
  // 3. A hand half out of the picture comes back from the tracker as a shape no hand can take.
  final junk = MuscleEngine(model, ForceModel.midi());
  final good = SyntheticPlayer(model, demo).observe(1, 0.5);
  junk.addFrame(0.0, [good]);
  junk.addFrame(0.1, [good]);
  final kept = [for (final h in junk.hands) Float64List.fromList(h.fitter.q)];
  final rj = math.Random(9);
  final scrambled = Float64List.fromList(good.world);
  for (var i = 15; i < 63; i++) {
    scrambled[i] = 0.06 * (rj.nextDouble() - 0.5); // fingers anywhere
  }
  junk.addFrame(0.2, [HandObservation(good.img, scrambled)]);
  var refused = false, moved = 0.0;
  for (var side = 0; side < 2; side++) {
    if (junk.hands[side].fitter.lastError > MuscleEngine.worstFit) refused = true;
    moved = math.max(moved, _maxDiff(kept[side], junk.hands[side].fitter.q));
  }
  check('a tracked shape no hand can take does not move the fingers shown', refused && moved == 0,
      'fit error ${math.max(junk.hands[0].fitter.lastError, junk.hands[1].fitter.lastError).toStringAsFixed(2)} rad');

  stdout.writeln('\n$_passed passed, $_failed failed');
  return _failed;
}

void main() {
  exitCode = runAll() == 0 ? 0 : 1;
}
