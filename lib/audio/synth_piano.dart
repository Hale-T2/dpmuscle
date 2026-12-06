import 'dart:math' as math;
import 'dart:typed_data';

/// A struck-string tone generator for the self-tests and the demo: decaying,
/// slightly inharmonic partials plus a short hammer thump, with amplitude
/// proportional to hammer velocity. It is silent (never played back); its
/// samples go straight into the same analyser the microphone feeds.
class SynthNote {
  SynthNote(this.t, this.midi, this.hammerVelocity, {this.held = 0.25});
  final double t;
  final int midi;
  final double hammerVelocity; // m/s
  final double held; // seconds until the key is released and the damper falls
}

class SynthPiano {
  SynthPiano({this.sampleRate = 48000, this.noiseDb = -66, int seed = 1}) : _rnd = math.Random(seed);
  final int sampleRate;
  final double noiseDb;
  final math.Random _rnd;
  final List<SynthNote> _notes = [];
  final Map<SynthNote, Float64List> _phase = {};

  /// Full-scale amplitude per m/s of hammer velocity (4 m/s gives about 0.5).
  static const double gain = 0.035;

  void add(SynthNote n) {
    _notes.add(n);
    _phase[n] = Float64List.fromList([for (var i = 0; i < 8; i++) _rnd.nextDouble() * 2 * math.pi]);
  }

  void clearBefore(double t) {
    _notes.removeWhere((n) {
      final gone = n.t < t - 4;
      if (gone) _phase.remove(n);
      return gone;
    });
  }

  /// [count] samples starting at time [t0].
  Float32List render(double t0, int count) {
    final out = Float32List(count);
    final noise = math.pow(10, noiseDb / 20).toDouble();
    for (var i = 0; i < count; i++) {
      out[i] = (_rnd.nextDouble() * 2 - 1) * noise * 1.7;
    }
    final t1 = t0 + count / sampleRate;
    const release = 0.05; // s, how fast the damper silences a released note
    final releaseStep = math.exp(-1 / (sampleRate * release));
    for (final n in _notes) {
      if (n.t >= t1 || t0 - n.t > n.held + 0.5) continue;
      final f0 = 440 * math.pow(2, (n.midi - 69) / 12).toDouble();
      final tau0 = (1.2 * math.sqrt(261.6 / f0)).clamp(0.25, 3.0);
      final a = gain * n.hammerVelocity, ph = _phase[n]!;
      final first = math.max(0, ((n.t - t0) * sampleRate).ceil());
      final dtFirst = t0 + first / sampleRate - n.t;
      for (var h = 1; h <= 8; h++) {
        final fh = h * f0 * math.sqrt(1 + 0.0003 * h * h);
        if (fh > 0.45 * sampleRate) break;
        final amp = a / math.pow(h, 1.2), tau = tau0 / math.sqrt(h), w = 2 * math.pi * fh;
        // Decay, damping and the sine are advanced by multiplication from one sample to the next.
        var env = math.exp(-dtFirst / tau), damp = dtFirst > n.held ? math.exp(-(dtFirst - n.held) / release) : 1.0;
        final envStep = math.exp(-1 / (sampleRate * tau));
        var sn = math.sin(w * dtFirst + ph[h - 1]), cs = math.cos(w * dtFirst + ph[h - 1]);
        final ds = math.sin(w / sampleRate), dc = math.cos(w / sampleRate);
        for (var i = first; i < count; i++) {
          final dt = dtFirst + (i - first) / sampleRate;
          var v = amp * env * damp;
          if (dt < 0.012) v *= 1 - math.exp(-dt / 0.0015); // the attack takes a millisecond or two
          out[i] += v * sn;
          final next = sn * dc + cs * ds;
          cs = cs * dc - sn * ds;
          sn = next;
          env *= envStep;
          if (dt > n.held) {
            damp *= releaseStep;
            if (damp < 1e-4) break;
          }
        }
      }
      for (var i = first; i < count; i++) {
        final dt = t0 + i / sampleRate - n.t;
        if (dt > 0.04) break;
        out[i] += 0.25 * a * math.exp(-dt / 0.005) * (_rnd.nextDouble() * 2 - 1); // hammer thump
      }
    }
    return out;
  }
}
