import 'dart:math' as math;
import 'dart:typed_data';

import '../audio/audio_analyzer.dart';
import '../audio/force_model.dart';
import 'hand_fit.dart';
import 'keyboard_map.dart';

/// Which finger played each note, and how hard it is pressing right now.
///
/// The sound or the MIDI message says WHEN a note began and how loud it was;
/// the camera says which fingertip went down at that moment and stayed down.
/// The fingertip positions around the note are compared with a keystroke's
/// shape, so the same rule works whether the tracker delivers 8 or 120 frames
/// a second, and a keystroke has to stand out from the tracking noise that is
/// measured as the program runs.
abstract final class TrackerConfig {
  static const double initialLag = 0.03; // s, sound stamped after the key reaches the bottom (microphone latency)
  static const double searchWindow = 0.10; // s either side, until the real lag has been learned
  static const double window = 0.03; // s either side afterwards (more when tracking is slow)
  static const double timingSigma = 0.022; // s, how sharply a keystroke must coincide with the sound
  static const int lagSamples = 6; // matches needed before the learned lag is trusted
  static const double descent = 0.05; // s a fingertip takes to bring a key down
  static const double minPress = 0.003; // m, a fingertip moving less than this did not play the note
  static const double minSignal = 3.0; // how many times its uncertainty a keystroke's depth must be
  static const double side = 0.07; // s of fingertip positions used before and after a keystroke, at least
  static const double chordSpread = 0.035; // s
  static const double chordShare = 0.5; // other fingers pressing this much of the deepest joined the chord
  static const double giveUpAfter = 0.6; // s without a usable camera frame before a note is left unmatched
  static const double onKey = 0.012; // m along the keyboard: how closely a fingertip must sit over a sounding key
  static const double nearSignal = 2.0; // a fingertip already over the right key needs less proof of a keystroke
  static const double clearlyNearest = 0.008; // m: lead over the next fingertip for a place alone to name a finger

  // How long a note keeps loading the finger in the display.
  static const double strikeHold = 0.10; // s at the full keystroke force
  static const double decay = 0.22; // s time constant afterwards
  static const double holdForce = 0.8; // N, enough to keep a key down (MIDI notes until released)
}

class NoteEvent {
  NoteEvent({
    required this.t,
    required this.midi,
    required this.levelDb,
    required this.velocity,
    required this.hammerSpeed,
    required this.force,
    required this.hand,
    required this.finger,
    required this.shownAt,
    this.descent = 0,
  });
  double t; // when the note sounded
  int? midi;
  double levelDb;
  int? velocity; // MIDI key velocity, null for a note heard by the microphone
  double? hammerSpeed;
  double? force; // N, average over the keystroke
  int hand; // 0 left, 1 right, -1 if no finger could be matched
  int finger; // 0 thumb .. 4 little finger, -1 if none
  double descent; // m/s, fingertip speed toward the keys (0 if the finger was named by its place on the keyboard)
  double shownAt; // when the match was made (the display starts here)
  double? releasedAt;

  String get label {
    final parts = <String>[
      if (midi != null) noteName(midi!) else 'note',
      if (hammerSpeed != null) ForceModel.dynamic(hammerSpeed!),
      if (force != null) '${force!.toStringAsFixed(1)} N',
      if (finger >= 0) '${hand == 0 ? 'left' : 'right'} ${kFingerNames[finger]}',
    ];
    return parts.join('  ');
  }
}

/// Fingertip heights above the palm, measured against a palm direction that is
/// averaged over a few frames. The palm turns slowly and the fingers move
/// fast, so steadying the palm removes most tracking jitter from the fingertip
/// speeds without slowing them down.
class PalmTracker {
  PalmTracker({this.timeConstant = 0.06});
  final double timeConstant;
  final Float64List _normal = Float64List(3), _rot = Float64List(9);
  bool _init = false;
  double _t = 0;

  /// Five fingertip heights in metres, positive toward the palm side.
  Float64List press(Float64List p, double t, double palmarSign) {
    palmFrame(p, _rot);
    if (!_init || t - _t > 0.5) {
      _normal[0] = _rot[6];
      _normal[1] = _rot[7];
      _normal[2] = _rot[8];
      _init = true;
    } else {
      // With slow tracking the palm direction is still averaged over about two frames.
      final step = math.max(t - _t, 1e-3);
      final a = 1 - math.exp(-step / math.max(timeConstant, 0.8 * step));
      var x = _normal[0] + a * (_rot[6] - _normal[0]);
      var y = _normal[1] + a * (_rot[7] - _normal[1]);
      var z = _normal[2] + a * (_rot[8] - _normal[2]);
      final l = math.max(math.sqrt(x * x + y * y + z * z), 1e-12);
      _normal[0] = x / l;
      _normal[1] = y / l;
      _normal[2] = z / l;
    }
    _t = t;
    var cx = 0.0, cy = 0.0, cz = 0.0;
    for (final i in const [0, 5, 9, 13, 17]) {
      cx += p[i * 3] / 5;
      cy += p[i * 3 + 1] / 5;
      cz += p[i * 3 + 2] / 5;
    }
    final out = Float64List(5);
    for (var f = 0; f < 5; f++) {
      final i = kTips[f] * 3;
      out[f] = ((p[i] - cx) * _normal[0] + (p[i + 1] - cy) * _normal[1] + (p[i + 2] - cz) * _normal[2]) * palmarSign;
    }
    return out;
  }
}

/// The recent fingertip heights of one hand.
class _Track {
  final List<double> t = [];
  final List<Float64List> press = [];

  /// The five fingertips' places in the camera picture (x, y each), or null without a picture.
  final List<Float64List?> image = [];

  /// Tracking noise of each fingertip height, metres (standard deviation), measured as it runs.
  final Float64List noise = Float64List(5)..fillRange(0, 5, 0.0015);

  /// When each finger's last matched keystroke reached the bottom.
  final Float64List claimed = Float64List(5)..fillRange(0, 5, -1e9);

  /// Typical time between two tracked frames, seconds.
  double interval = 1 / 30;
  final List<double> _gaps = [];
  int _sinceNoise = 0;

  void add(double time, Float64List p, [Float64List? picture]) {
    if (t.isNotEmpty) {
      final gap = time - t.last;
      if (gap <= 0) return; // out of order: ignore
      if (gap < 0.5) {
        _gaps.add(gap);
        if (_gaps.length > 9) _gaps.removeAt(0);
        final sorted = List<double>.of(_gaps)..sort();
        interval = sorted[sorted.length ~/ 2];
      }
    }
    t.add(time);
    press.add(p);
    image.add(picture);
    if (++_sinceNoise >= 4) {
      _sinceNoise = 0;
      _measureNoise();
    }
    if (t.length > 320) {
      t.removeRange(0, 80);
      press.removeRange(0, 80);
      image.removeRange(0, 80);
    }
  }

  /// The fingertips' places in the picture in the frame nearest to [time], if one is near enough.
  Float64List? pictureAt(double time) {
    var best = -1;
    var bd = math.max(0.12, 1.5 * interval);
    for (var i = t.length - 1; i >= 0; i--) {
      final d = (t[i] - time).abs();
      if (d < bd && image[i] != null) {
        bd = d;
        best = i;
      }
      if (t[i] < time - bd) break;
    }
    return best < 0 ? null : image[best];
  }

  /// Noise from the jumps between neighbouring frames. A fingertip that is not playing only
  /// jitters, and the median ignores the few jumps that are real keystrokes.
  void _measureNoise() {
    final first = math.max(1, t.length - 32);
    if (t.length - first < 8) return;
    final jumps = <double>[];
    for (var f = 0; f < 5; f++) {
      jumps.clear();
      for (var i = first; i < t.length; i++) {
        if (t[i] - t[i - 1] < 0.4) jumps.add((press[i][f] - press[i - 1][f]).abs());
      }
      if (jumps.length < 6) continue;
      jumps.sort();
      // For pure noise of standard deviation s, the median jump is 0.954 s.
      final sigma = (jumps[jumps.length ~/ 2] / 0.954).clamp(0.0003, 0.008);
      noise[f] += 0.3 * (sigma - noise[f]);
    }
  }

  /// How far fingertip [f] went down in a keystroke that reached the bottom at time [bottom]:
  /// the depth in metres and how many times its uncertainty that is. Null if the frames
  /// before or after are missing.
  ///
  /// A smooth step that ends at [bottom] is fitted to the positions around it. This works
  /// for any frame rate: with many frames it averages the noise, with few it comes down to
  /// "the first frame after minus the last frame before".
  (double, double)? step(int f, double bottom) {
    final reach = math.max(TrackerConfig.side, 1.3 * interval);
    final from = bottom - TrackerConfig.descent - reach, to = bottom + reach;
    var i0 = t.length;
    while (i0 > 0 && t[i0 - 1] >= from) {
      i0--;
    }
    var sw = 0.0, ss = 0.0, sh = 0.0;
    var lows = 0, highs = 0, n = 0;
    for (var i = i0; i < t.length && t[i] <= to; i++) {
      final x = ((t[i] - (bottom - TrackerConfig.descent)) / TrackerConfig.descent).clamp(0.0, 1.0);
      final shape = x * x * (3 - 2 * x);
      // Frames long before or long after count for less: the finger may have moved for other reasons.
      final away = t[i] < bottom ? (bottom - TrackerConfig.descent - t[i]) : (t[i] - bottom);
      final w = away <= 0.05 ? 1.0 : math.exp(-(away - 0.05) / 0.10);
      sw += w;
      ss += w * shape;
      sh += w * press[i][f];
      if (shape < 0.25) lows++;
      if (shape > 0.75) highs++;
      n++;
    }
    if (n < 2 || lows == 0 || highs == 0) return null;
    final sm = ss / sw, hm = sh / sw;
    var sxx = 0.0, sxy = 0.0, sww = 0.0;
    for (var i = i0; i < i0 + n; i++) {
      final x = ((t[i] - (bottom - TrackerConfig.descent)) / TrackerConfig.descent).clamp(0.0, 1.0);
      final shape = x * x * (3 - 2 * x);
      final away = t[i] < bottom ? (bottom - TrackerConfig.descent - t[i]) : (t[i] - bottom);
      final w = away <= 0.05 ? 1.0 : math.exp(-(away - 0.05) / 0.10);
      sxx += w * (shape - sm) * (shape - sm);
      sxy += w * (shape - sm) * (press[i][f] - hm);
      sww += w * w * (shape - sm) * (shape - sm);
    }
    if (sxx < 1e-9) return null;
    final depth = sxy / sxx;
    final uncertainty = noise[f] * math.sqrt(sww) / sxx;
    return (depth, depth / math.max(uncertainty, 1e-9));
  }
}

class _Candidate {
  _Candidate(this.depth, this.signal, this.bottom, this.press, [this.place = 1]);

  /// How far the fingertip went down (m), how many times its uncertainty that is, and when it
  /// reached the bottom.
  final double depth, signal, bottom;

  /// The keystroke's own strength as evidence: depth, weighted by how well its moment fits the sound.
  final double press;

  /// 0..1: how well the fingertip's place fits the sounding key (1 while the keys are not known).
  final double place;

  double get score => press * place;
}

class NoteTracker {
  NoteTracker(this.forceModel, {double cameraLatency = 0}) : _lag = TrackerConfig.initialLag - cameraLatency;

  ForceModel forceModel;
  final List<_Track> _tracks = [_Track(), _Track()];
  final List<PalmTracker> _palms = [PalmTracker(), PalmTracker()];
  final List<NoteOnset> _pending = [];
  final List<double> _lags = [];
  double _lag;

  /// Recent notes, oldest first.
  final List<NoteEvent> events = [];
  int matched = 0, unmatched = 0;

  /// Measured delay from a key reaching the bottom (camera time) to its note (sound time).
  double get lag => _lag;
  bool get lagLearned => _lags.length >= TrackerConfig.lagSamples;

  /// Typical time between tracked frames of the hand seen most recently, seconds.
  double get frameInterval {
    final a = _tracks[0], b = _tracks[1];
    if (a.t.isEmpty && b.t.isEmpty) return 1 / 30;
    if (a.t.isEmpty) return b.interval;
    if (b.t.isEmpty) return a.interval;
    return a.t.last >= b.t.last ? a.interval : b.interval;
  }

  /// [points]: the 21 landmarks in metres, any orientation, of hand [hand]
  /// (0 left, 1 right); [palmarSign]: which way along the palm's third axis
  /// the palm faces.
  ///
  /// [picture]: the same 21 landmarks as placed in the camera picture (x, y from 0 to 1, then a
  /// third number that is ignored). With it the tracker also learns where the keys are.
  void addHand(double t, int hand, Float64List points, double palmarSign, [Float64List? picture]) {
    Float64List? tips;
    if (picture != null) {
      tips = Float64List(10);
      for (var f = 0; f < 5; f++) {
        tips[f * 2] = picture[kTips[f] * 3];
        tips[f * 2 + 1] = picture[kTips[f] * 3 + 1];
      }
    }
    _tracks[hand].add(t, _palms[hand].press(points, t, palmarSign), tips);
  }

  /// Where the keys are in the camera picture, learned from the notes played.
  final KeyboardMap keyboard = KeyboardMap();

  /// Notes given to a finger because of its place over the key alone, without a visible keystroke.
  int placed = 0;

  void addNote(NoteOnset onset) {
    if (onset.velocity == null) forceModel.hear(onset.levelDb); // keeps an uncalibrated scale sensible
    _pending.add(onset);
  }

  void noteOff(int midi, double t) {
    for (var i = events.length - 1; i >= 0; i--) {
      final e = events[i];
      if (e.midi == midi && e.releasedAt == null) {
        e.releasedAt = t;
        return;
      }
    }
  }

  double _latestFrame() {
    var latest = -1e9;
    for (final tr in _tracks) {
      if (tr.t.isNotEmpty && tr.t.last > latest) latest = tr.t.last;
    }
    return latest;
  }

  /// Matches the notes whose camera frames have arrived. Returns the new events.
  List<NoteEvent> update(double now) {
    final out = <NoteEvent>[];
    final gap = frameInterval;
    // How far from the expected moment a keystroke is looked for, and how sharply it is preferred.
    final half = lagLearned ? math.max(TrackerConfig.window, 0.35 * gap) : TrackerConfig.searchWindow;
    final sigma = lagLearned ? math.max(TrackerConfig.timingSigma, 0.3 * gap) : 0.04;
    // Fingers that came down within this time of each other cannot be told apart in time.
    final together = math.max(TrackerConfig.chordSpread, 0.8 * gap);
    while (_pending.isNotEmpty) {
      final o = _pending.first;
      final expect = o.t - _lag; // camera time at which the key reached the bottom
      final need = expect + half + math.max(0.05, 0.9 * gap); // frames up to here show the finger held down
      if (_latestFrame() < need && now - o.t < TrackerConfig.giveUpAfter) {
        break; // the frames that could show this keystroke are still on their way
      }
      _pending.removeAt(0);
      // Where every fingertip was in the picture as the key went down, and, once the keyboard has
      // been found there, how far each was from the key that sounded.
      final tips = Float64List(20)..fillRange(0, 20, double.nan);
      for (var hand = 0; hand < 2; hand++) {
        final pic = _tracks[hand].pictureAt(expect + 0.02);
        if (pic != null) tips.setRange(hand * 10, hand * 10 + 10, pic);
      }
      final offKey = Float64List(10)..fillRange(0, 10, double.nan);
      final placing = keyboard.known && o.midi != null;
      final reach = math.max(TrackerConfig.onKey, 1.5 * keyboard.spread);
      if (placing) {
        final key = Keys.position(o.midi!);
        for (var f = 0; f < 10; f++) {
          if (tips[f * 2].isFinite) offKey[f] = (keyboard.positionAt(tips[f * 2], tips[f * 2 + 1])! - key).abs();
        }
      }
      // Each fingertip's best keystroke near the expected moment, judged first by the movement alone:
      // once with the full proof asked of any finger, once with the lesser proof asked of a
      // fingertip that is already known to sit on the sounding key.
      final strokes = <int, _Candidate>{}, faint = <int, _Candidate>{}; // key: hand * 5 + finger
      for (var hand = 0; hand < 2; hand++) {
        final tr = _tracks[hand];
        if (tr.t.isEmpty || tr.t.last < expect - 0.05) continue; // this hand was not in view
        for (var k = 0; k < 5; k++) {
          for (final (into, needed) in [(strokes, TrackerConfig.minSignal), (faint, TrackerConfig.nearSignal)]) {
            _Candidate? best;
            var ties = 0;
            var tieSum = 0.0;
            for (var shift = -half; shift <= half + 1e-9; shift += 0.01) {
              final bottom = expect + shift;
              if ((bottom - tr.claimed[k]).abs() < together) continue; // that keystroke already has its note
              final fit = tr.step(k, bottom);
              if (fit == null) continue;
              final (depth, signal) = fit;
              if (depth < TrackerConfig.minPress || signal < needed) continue;
              final press = depth * math.exp(-0.5 * (shift / sigma) * (shift / sigma));
              if (best == null || press > best.press * 1.02) {
                best = _Candidate(depth, signal, bottom, press);
                ties = 1;
                tieSum = bottom;
              } else if (press > best.press * 0.98) {
                // With few frames many moments fit equally well: take the middle of them.
                ties++;
                tieSum += bottom;
              }
            }
            if (best != null) {
              into[hand * 5 + k] = ties > 1 ? _Candidate(best.depth, best.signal, tieSum / ties, best.press) : best;
            }
            if (!placing) break; // the lesser proof is only ever used with the keys' places
          }
        }
      }
      // A keystroke so clear that it names its finger by itself: far ahead of every other finger's.
      // It teaches the delay between camera and sound, and it is the independent witness against
      // which the map of the keys is checked.
      var clear = -1;
      {
        var first = -1;
        var runnerUp = 0.0;
        for (final k in strokes.keys) {
          final c = strokes[k]!;
          if (first < 0 || c.press > strokes[first]!.press) {
            if (first >= 0) runnerUp = strokes[first]!.press;
            first = k;
          } else if (c.press > runnerUp) {
            runnerUp = c.press;
          }
        }
        if (first >= 0 && strokes[first]!.signal >= 5 && strokes[first]!.press >= 2 * runnerUp) clear = first;
      }
      // Then by place: a fingertip far from the sounding key did not play it, and one right on it
      // needs less proof. A microphone names only one key of a chord, so there a far finger may
      // still have played another key of it: it stays in the running, at a disadvantage.
      final cands = <int, _Candidate>{};
      for (var k = 0; k < 10; k++) {
        final off = offKey[k];
        final judged = placing && off.isFinite;
        if (judged && off > 3 * reach && o.velocity != null) continue;
        final c = judged && off <= reach ? (strokes[k] ?? faint[k]) : strokes[k];
        if (c == null) continue;
        var place = judged ? math.exp(-0.5 * (off / reach) * (off / reach)) : 1.0;
        if (o.velocity == null) place = 0.15 + 0.85 * place;
        cands[k] = _Candidate(c.depth, c.signal, c.bottom, c.press, place);
      }
      if (cands.isEmpty && placing) {
        // No keystroke stood out from the noise, but one fingertip sits on the key that sounded.
        var best = -1;
        var runnerUp = double.infinity;
        for (var f = 0; f < 10; f++) {
          if (!offKey[f].isFinite) continue;
          if (best < 0 || offKey[f] < offKey[best]) {
            if (best >= 0) runnerUp = offKey[best];
            best = f;
          } else if (offKey[f] < runnerUp) {
            runnerUp = offKey[f];
          }
        }
        if (best >= 0 &&
            offKey[best] <= reach &&
            runnerUp - offKey[best] >= TrackerConfig.clearlyNearest &&
            (expect - _tracks[best ~/ 5].claimed[best % 5]).abs() >= together) {
          cands[best] = _Candidate(0, 0, expect, 1e-9); // named by its place alone
        }
      }
      if (cands.isEmpty) {
        unmatched++;
        final e = NoteEvent(
          t: o.t,
          midi: o.midi,
          levelDb: o.levelDb,
          velocity: o.velocity,
          hammerSpeed: forceModel.hammerSpeed(o.levelDb),
          force: forceModel.keyForce(o.levelDb),
          hand: -1,
          finger: -1,
          shownAt: now,
        );
        events.add(e);
        out.add(e);
        if (o.midi != null) keyboard.addNote(o.midi!, tips, knownFinger: clear);
        continue;
      }
      var leadKey = cands.keys.first;
      for (final k in cands.keys) {
        if (cands[k]!.score > cands[leadKey]!.score) leadKey = k;
      }
      final lead = cands[leadKey]!;
      final members = <int>[leadKey];
      if (o.velocity == null) {
        // Microphone: one sound can be several keys. Fingers that came down together with the
        // deepest one played a chord with it; the sound's energy is shared equally.
        for (final k in cands.keys) {
          final c = cands[k]!;
          if (k != leadKey &&
              c.depth >= TrackerConfig.chordShare * lead.depth &&
              (c.bottom - lead.bottom).abs() <= together) {
            members.add(k);
          }
        }
      }
      final level = o.levelDb - 10 * math.log(members.length) / math.ln10;
      final speed = forceModel.hammerSpeed(level), force = forceModel.keyForce(level);
      // Learn the camera-to-sound delay only from clear-cut single notes.
      if (members.length == 1 && clear == leadKey) {
        _lags.add(o.t - lead.bottom);
        if (_lags.length > 40) _lags.removeAt(0);
        if (_lags.length >= TrackerConfig.lagSamples) {
          final s = List<double>.of(_lags)..sort();
          _lag = s.length.isOdd ? s[s.length ~/ 2] : 0.5 * (s[s.length ~/ 2 - 1] + s[s.length ~/ 2]);
        }
      }
      if (o.midi != null && members.length == 1) {
        // Every single note of known pitch helps to find the keys in the picture; a clear-cut
        // keystroke also says which fingertip was on the key, whatever the map made of it.
        keyboard.addNote(o.midi!, tips, knownFinger: clear);
      }
      if (lead.depth == 0) placed++;
      for (final key in members) {
        final c = cands[key]!;
        final hand = key ~/ 5, finger = key % 5;
        _tracks[hand].claimed[finger] = c.bottom; // one keystroke answers for one note
        matched++;
        final e = NoteEvent(
          t: o.t,
          midi: members.length == 1 ? o.midi : null,
          levelDb: level,
          velocity: o.velocity,
          hammerSpeed: speed,
          force: force,
          hand: hand,
          finger: finger,
          descent: c.depth / TrackerConfig.descent,
          shownAt: now,
        );
        events.add(e);
        out.add(e);
      }
    }
    _orderChords(out, together);
    if (events.length > 64) events.removeRange(0, events.length - 64);
    return out;
  }

  /// Keys that went down together in one hand (or closer in time than the camera can tell
  /// apart): the camera cannot say which finger took which key, but the hand can. Low to
  /// high runs little finger to thumb in the left hand and thumb to little finger in the right.
  static void _orderChords(List<NoteEvent> events, double together) {
    for (var hand = 0; hand < 2; hand++) {
      final mine = [
        for (final e in events)
          if (e.hand == hand && e.midi != null && e.velocity != null) e,
      ];
      var start = 0;
      for (var i = 1; i <= mine.length; i++) {
        if (i < mine.length && mine[i].t - mine[start].t <= together) continue;
        final group = mine.sublist(start, i);
        if (group.length > 1) {
          final fingers = [for (final g in group) g.finger]..sort();
          final byPitch = List<NoteEvent>.of(group)..sort((a, b) => a.midi!.compareTo(b.midi!));
          final data = [
            for (final g in byPitch) (g.midi, g.t, g.levelDb, g.velocity, g.hammerSpeed, g.force),
          ];
          for (var k = 0; k < group.length; k++) {
            final g = group[k];
            g.finger = hand == 0 ? fingers[group.length - 1 - k] : fingers[k];
            final d = data[k];
            g.midi = d.$1;
            g.t = d.$2;
            g.levelDb = d.$3;
            g.velocity = d.$4;
            g.hammerSpeed = d.$5;
            g.force = d.$6;
          }
        }
        start = i;
      }
    }
  }

  /// Force each fingertip is taken to be applying right now, newtons: [left, right], five each.
  List<Float64List> tipForces(double now) {
    final forces = [Float64List(5), Float64List(5)];
    for (final e in events) {
      if (e.finger < 0 || e.force == null) continue;
      final dt = now - e.shownAt;
      if (dt < 0) continue;
      var f = dt <= TrackerConfig.strikeHold
          ? e.force!
          : e.force! * math.exp(-(dt - TrackerConfig.strikeHold) / TrackerConfig.decay);
      if (e.velocity != null) {
        // A MIDI key is still held until its note-off arrives.
        if (e.releasedAt == null) {
          if (dt < 8.0) f = math.max(f, math.min(e.force!, TrackerConfig.holdForce));
        } else if (now > e.releasedAt!) {
          f *= math.exp(-(now - e.releasedAt!) / 0.05);
        }
      }
      if (f > 0.02 && f > forces[e.hand][e.finger]) forces[e.hand][e.finger] = f;
    }
    return forces;
  }
}
