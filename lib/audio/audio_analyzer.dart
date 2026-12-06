import 'dart:math' as math;
import 'dart:typed_data';

import 'fft.dart';
import 'force_model.dart';

/// One note start heard by the microphone.
class NoteOnset {
  const NoteOnset(this.t, this.levelDb, this.midi, this.confidence, this.brightness, {this.velocity});

  /// A key pressed on a piano with MIDI: the pitch is exact and the loudness is the
  /// key velocity the piano measured itself.
  NoteOnset.midi(this.t, int key, int this.velocity)
      : levelDb = ForceModel.midiLevelDb(velocity),
        midi = key,
        confidence = 1,
        brightness = double.nan;

  /// MIDI key velocity 1..127, or null for a note heard by the microphone.
  final int? velocity;

  /// Time of the attack, in the same clock as the camera frames (seconds).
  final double t;

  /// Sound energy the attack ADDED, in dB relative to the input's full scale
  /// (before any digital gain, so changing the gain does not change it).
  /// Measured as an increase, so a note played over ringing notes or with
  /// the pedal down is not credited with their sound.
  final double levelDb;

  /// Strongest new pitch as a MIDI note number (60 = middle C), or null when
  /// unclear. Reliable for single notes from about C2 up; a chord gives one note.
  final int? midi;
  final double confidence;

  /// Share of the attack's added energy that lies above 2 kHz, 0..1. A harder
  /// blow compresses the hammer felt and brightens the tone, so within one
  /// register this rises with hammer speed and, unlike loudness, does not
  /// depend on how far away the microphone is. Exported for study; the force
  /// estimate does not use it.
  final double brightness;
}

/// Tunable numbers of the listener. Counts of frames assume the default frame
/// spacing of about 5 ms, which every supported sample rate keeps.
class AudioConfig {
  static const double windowSeconds = 0.0213; // analysis window; rounded to a power of two in samples
  static const double bandLowHz = 80, bandHighHz = 8000, brightHz = 2000;

  // An onset needs either a large jump in spectral flux, or a moderate jump together with a
  // high-frequency transient. Ratios are relative to the median of the previous 110 ms.
  static const double fluxFloor = 2.0, fluxRatio = 4.5;
  static const double thumpFluxRatio = 1.8, thumpFloor = 1.0, thumpRatio = 4.0;
  static const int minGapFrames = 7; // about 37 ms between onsets: up to 25 notes per second
  static const double minLevelDb = -72;
  static const double attackBiasFrames = 1.6; // where the attack sits inside the frame that detects it

  /// Sample rates offered in the app. 44.1 and 48 kHz work on every tablet; 96 kHz needs
  /// a microphone that supports it and brings no benefit for force (the band of interest ends at 8 kHz).
  static const List<int> sampleRates = [44100, 48000, 96000];
  static const double minGainDb = -12, maxGainDb = 36;
}

/// Streaming onset, loudness and pitch analysis of the piano sound.
///
/// Sound is analysed about 187 times a second regardless of the camera frame
/// rate, which is what lets the app keep up with fast passages: the microphone
/// supplies WHEN each note began and HOW loud it was, the camera supplies
/// WHICH finger played it.
class AudioAnalyzer {
  AudioAnalyzer({this.sampleRate = 48000, this.gainDb = 0})
      : window = _windowFor(sampleRate),
        hop = _windowFor(sampleRate) ~/ 4,
        pitchWindow = _windowFor(sampleRate) * 4 {
    _fft = Fft(window);
    _pitchFft = Fft(pitchWindow);
    _hann = hannWindow(window);
    _pitchHann = hannWindow(pitchWindow);
    _cap = window * 32;
    _ring = Float32List(_cap);
    _re = Float64List(window);
    _im = Float64List(window);
    _pre = Float64List(pitchWindow);
    _pim = Float64List(pitchWindow);
    final binHz = sampleRate / window;
    _kLo = math.max(1, (AudioConfig.bandLowHz / binHz).round());
    _kHi = math.min(window ~/ 2 - 1, (AudioConfig.bandHighHz / binHz).round());
    _kThump = _kHi * 3 ~/ 8; // above about 3 kHz
    _kBright = (AudioConfig.brightHz / binHz).round();
    var s2 = 0.0;
    for (final w in _hann) {
      s2 += w * w;
    }
    _powerScale = 2 / (window * s2);
    _log = [for (var i = 0; i < 3; i++) Float64List(_kHi + 1)];
    _power = [for (var i = 0; i < _specHist; i++) Float64List(_kHi + 1)];
  }

  // The power of two nearest to 21 ms: 1024 samples at 44.1 and 48 kHz, 2048 at 96 kHz.
  static int _windowFor(int rate) {
    final want = rate * AudioConfig.windowSeconds;
    var w = 256;
    while (w * 1.414 < want) {
      w *= 2;
    }
    return w;
  }

  final int sampleRate;
  final int window, hop, pitchWindow;

  /// Digital gain applied before analysis. It moves quiet or distant microphones into the
  /// detector's working range. It cannot undo overload at the microphone, and it does not
  /// change the loudness values reported, which are always referred to the input.
  double gainDb;

  late final Fft _fft, _pitchFft;
  late final Float64List _hann, _pitchHann, _re, _im, _pre, _pim;
  late final Float32List _ring;
  late final int _cap, _kLo, _kHi, _kThump, _kBright;
  late final double _powerScale;
  late final List<Float64List> _log, _power;

  static const int _hist = 512, _specHist = 32;
  final Float64List _flux = Float64List(_hist), _fluxHi = Float64List(_hist), _frameGain = Float64List(_hist);
  final List<int> _pending = [];

  int _n = 0; // samples received
  int _frame = 0; // frames analysed
  int _lastOnsetFrame = -1000;
  double _tRef = 0;
  int _nRef = 0;
  double _meter = 0;
  int _clipHold = 0;

  /// Short-term level at the input (before gain) in dB full scale, for the level meter.
  double get inputDb => 10 * math.log(_meter + 1e-12) / math.ln10;

  /// True for about a second after the input itself hits full scale.
  bool get clipping => _clipHold > 0;

  double _timeOf(num sample) => _tRef + (sample - _nRef) / sampleRate;

  void reset() {
    _n = 0;
    _frame = 0;
    _lastOnsetFrame = -1000;
    _pending.clear();
    _flux.fillRange(0, _hist, 0);
    _fluxHi.fillRange(0, _hist, 0);
  }

  /// Feeds [samples] (range -1..1) whose first sample was captured at [tFirst]
  /// seconds. Returns the onsets that became final during this call (each
  /// about 80 ms after its attack, the time needed to measure level and pitch).
  List<NoteOnset> addSamples(Float32List samples, double tFirst) {
    if (_n > 0 && (tFirst - _timeOf(_n)).abs() > 0.08) reset(); // gap in the stream
    _tRef = tFirst;
    _nRef = _n;
    final gain = math.pow(10, gainDb / 20).toDouble();
    var sum = 0.0;
    for (var i = 0; i < samples.length; i++) {
      final v = samples[i];
      _ring[(_n + i) % _cap] = v * gain;
      sum += v * v;
      if (v > 0.985 || v < -0.985) _clipHold = sampleRate;
    }
    if (samples.isNotEmpty) _meter += 0.3 * (sum / samples.length - _meter);
    if (_clipHold > 0) _clipHold -= samples.length;
    _n += samples.length;

    final out = <NoteOnset>[];
    while (_frame * hop + window <= _n) {
      _analyseFrame();
      final j = _frame;
      _frame++;
      _pickPeak(j - 3);
      while (_pending.isNotEmpty && j >= _pending.first + 15) {
        final onset = _finalise(_pending.removeAt(0));
        if (onset != null) out.add(onset);
      }
    }
    return out;
  }

  void _analyseFrame() {
    final start = _frame * hop;
    for (var i = 0; i < window; i++) {
      _re[i] = _ring[(start + i) % _cap] * _hann[i];
      _im[i] = 0;
    }
    _fft.transform(_re, _im);
    final cur = _log[_frame % 3], old = _log[(_frame + 1) % 3]; // old = two frames back
    final power = _power[_frame % _specHist];
    var flux = 0.0, fluxHi = 0.0;
    for (var k = _kLo; k <= _kHi; k++) {
      final p = (_re[k] * _re[k] + _im[k] * _im[k]) * _powerScale;
      power[k] = p;
      // Log compression makes a soft attack count nearly as much as a loud one.
      final l = math.log(1 + 2000 * math.sqrt(p));
      if (_frame >= 2 && l > old[k]) {
        flux += l - old[k];
        if (k >= _kThump) fluxHi += l - old[k];
      }
      cur[k] = l;
    }
    _flux[_frame % _hist] = flux;
    _fluxHi[_frame % _hist] = fluxHi;
    _frameGain[_frame % _hist] = gainDb;
  }

  void _pickPeak(int c) {
    if (c < 26 || c - _lastOnsetFrame < AudioConfig.minGapFrames) return;
    final f = _flux[c % _hist];
    for (var i = -3; i <= 3; i++) {
      if (i != 0 && _flux[(c + i) % _hist] > f) return;
    }
    final recent = <double>[for (var i = 4; i <= 24; i++) _flux[(c - i) % _hist]]..sort();
    final recentHi = <double>[for (var i = 4; i <= 24; i++) _fluxHi[(c - i) % _hist]]..sort();
    final med = recent[recent.length ~/ 2], medHi = recentHi[recentHi.length ~/ 2];
    // A hammer blow is sudden and broadband. Partials of ringing notes beating against each
    // other also raise the flux, but slowly, in a few bins, and without the high-frequency thump.
    final broadband = f >= AudioConfig.fluxFloor + AudioConfig.fluxRatio * med;
    final thump = f >= AudioConfig.fluxFloor + AudioConfig.thumpFluxRatio * med &&
        _fluxHi[c % _hist] >= AudioConfig.thumpFloor + AudioConfig.thumpRatio * medHi;
    if (!broadband && !thump) return;
    _lastOnsetFrame = c;
    _pending.add(c);
  }

  NoteOnset? _finalise(int c) {
    // Energy that appeared, frequency bin by frequency bin, between a frame that ends before the
    // attack and one that starts after it. Bins that only decayed (ringing notes) are ignored.
    final after = _power[(c + 2) % _specHist], before = _power[(c - 3) % _specHist];
    var added = 0.0, bright = 0.0;
    for (var k = _kLo; k <= _kHi; k++) {
      final d = after[k] - before[k];
      if (d > 0) {
        added += d;
        if (k >= _kBright) bright += d;
      }
    }
    if (added <= 0) return null;
    // Refer the level to the input: take off the gain that was in force at that moment.
    final db = 10 * math.log(added) / math.ln10 - _frameGain[(c + 2) % _hist];
    if (db < AudioConfig.minLevelDb) return null;
    final attack = (c + AudioConfig.attackBiasFrames) * hop;
    final pitch = _pitch(attack.round());
    return NoteOnset(_timeOf(attack), db, pitch.$1, pitch.$2, bright / added);
  }

  Float64List _spectrum(int start) {
    for (var i = 0; i < pitchWindow; i++) {
      final s = start + i;
      _pre[i] = (s < 0 || s >= _n || _n - s > _cap) ? 0 : _ring[s % _cap] * _pitchHann[i];
      _pim[i] = 0;
    }
    _pitchFft.transform(_pre, _pim);
    final m = Float64List(pitchWindow ~/ 2);
    for (var k = 0; k < m.length; k++) {
      m[k] = math.sqrt(_pre[k] * _pre[k] + _pim[k] * _pim[k]);
    }
    return m;
  }

  /// Strongest NEW pitch: partials present after the attack but not before it,
  /// matched against a harmonic series for every piano key.
  (int?, double) _pitch(int attack) {
    final after = _spectrum(attack), before = _spectrum(attack - pitchWindow - hop);
    final binHz = sampleRate / pitchWindow;
    final kMax = math.min(after.length - 2, (7000 / binHz).round());
    final d = Float64List(kMax + 2);
    var top = 0.0;
    for (var k = 2; k <= kMax + 1; k++) {
      d[k] = math.max(0.0, after[k] - before[k]);
      if (d[k] > top) top = d[k];
    }
    if (top <= 0) return (null, 0);
    final freqs = <double>[], mags = <double>[];
    var total = 0.0;
    for (var k = 3; k <= kMax; k++) {
      if (d[k] > d[k - 1] && d[k] >= d[k + 1] && d[k] > 0.04 * top) {
        final a = math.log(d[k - 1] + 1e-12), b = math.log(d[k]), c = math.log(d[k + 1] + 1e-12);
        final den = a - 2 * b + c;
        final shift = den == 0 ? 0.0 : (0.5 * (a - c) / den).clamp(-0.5, 0.5);
        freqs.add((k + shift) * binHz);
        mags.add(d[k]);
        total += d[k];
      }
    }
    if (freqs.isEmpty) return (null, 0);
    int? best;
    var bestScore = 0.0;
    for (var midi = 28; midi <= 100; midi++) {
      final f0 = 440 * math.pow(2, (midi - 69) / 12).toDouble();
      var score = 0.0, weight = 1.0;
      var matched = 0;
      for (var h = 1; h <= 8; h++, weight *= 0.85) {
        final fh = h * f0 * math.sqrt(1 + 0.0003 * h * h); // stiff strings run slightly sharp
        if (fh > 7000) break;
        var m = 0.0;
        for (var p = 0; p < freqs.length; p++) {
          if ((1200 * math.log(freqs[p] / fh) / math.ln2).abs() <= 40 && mags[p] > m) m = mags[p];
        }
        if (m > 0) matched++;
        score += weight * m;
      }
      if ((matched >= 2 || f0 > 1500) && score > bestScore * 1.02) {
        bestScore = score;
        best = midi;
      }
    }
    final confidence = bestScore / total;
    return (confidence > 0.3 ? best : null, confidence);
  }
}

const List<String> _noteNames = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];

/// "C4" for 60, "A0" for 21.
String noteName(int midi) => '${_noteNames[midi % 12]}${midi ~/ 12 - 1}';
