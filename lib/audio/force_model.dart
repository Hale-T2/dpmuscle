import 'dart:math' as math;

/// From how loud a note was to how hard the key had to be pushed.
///
/// What sound can and cannot tell you:
///  * Loudness is set by the hammer's speed when it meets the string, and the
///    peak sound amplitude is proportional to that speed. So loudness gives
///    hammer speed, and through the action's leverage, key speed.
///  * The same key speed can be reached by a sharp blow or a steady push, so
///    sound does not fix the force-versus-time curve. What it does fix is the
///    WORK done on the key, and from that the average force over the keystroke.
///  * Force that goes on pressing into the keybed after the hammer has left
///    makes no sound. This estimate is therefore a lower bound on what the
///    finger did: the force the note needed, not everything the player spent.
///
/// The numbers are an estimate good for comparing fingers, hands and takes on
/// one piano in one session. Treat absolute newtons as right to within about
/// a factor of two unless the action constants below are measured.
class ForceModel {
  /// Hammer speeds (m/s) assumed for the two calibration touches: the softest
  /// note that still sounds reliably, and a comfortable fortissimo.
  static const double softHammerSpeed = 0.5, loudHammerSpeed = 4.0;

  /// No pianist's hammer goes faster than about this, so no reading is allowed above it. It
  /// bounds the damage when the loudness scale is wrong (an uncalibrated microphone).
  static const double maxHammerSpeed = 7.0;

  /// Before calibration, the loudest notes heard so far are taken to be this fast (forte).
  static const double assumedLoudSpeed = 3.2;

  /// Upright action constants for a Yamaha P121-class piano. Measure and
  /// replace them for tighter numbers: [keyTravel] with a ruler, [downWeight]
  /// with coins on the key front until it sinks (pedal down), and
  /// [effectiveMass] from the action's regulation data if you have it.
  static const double actionRatio = 5.0; // hammer travel / key travel
  static const double keyTravel = 0.010; // m, key dip
  static const double downWeight = 0.55; // N, static force that just moves the key (about 55 g)
  static const double effectiveMass = 0.30; // kg, hammer and levers as felt at the key front

  /// [fallbackReferenceDb]: level taken as a hammer speed of 1 m/s until the two calibration
  /// notes have been played, so that an uncalibrated microphone still gives a rough figure.
  /// After a few notes that guess is replaced by the playing itself: see [hear].
  ForceModel({this.fallbackReferenceDb});

  /// For a piano with MIDI. Its notes arrive as key velocities, which [midiLevelDb] puts on a
  /// scale where 0 dB is a hammer speed of 1 m/s, so no loudness calibration is needed.
  ForceModel.midi() : _fixedReferenceDb = 0;

  double? _fixedReferenceDb;
  double? fallbackReferenceDb;
  double? softDb, loudDb;

  bool get isCalibrated => _fixedReferenceDb != null || softDb != null || loudDb != null;

  final List<double> _heard = [];
  double? _heardReferenceDb;

  /// Forgets the loudness heard so far (a different microphone hears a different level).
  void forgetHeard() {
    _heard.clear();
    _heardReferenceDb = null;
  }

  /// Tells an uncalibrated model how loud a note was. How loud a microphone hears a piano depends
  /// on the tablet, the room and the distance, so a fixed guess can be far out. Instead the
  /// loudest tenth of the recent notes is taken to be forte. The figures are then of the right
  /// order whatever the microphone, but they cannot tell a quiet piece from a loud one: for that,
  /// calibrate. Does nothing once the model is calibrated.
  void hear(double levelDb) {
    if (isCalibrated || fallbackReferenceDb == null || !levelDb.isFinite) return;
    _heard.add(levelDb);
    if (_heard.length > 120) _heard.removeAt(0);
    if (_heard.length < 8) return;
    final sorted = List<double>.of(_heard)..sort();
    final loud = sorted[((sorted.length - 1) * 0.9).round()];
    _heardReferenceDb = loud - 20 * math.log(assumedLoudSpeed) / math.ln10;
  }

  /// MIDI velocities taken as the softest and loudest calibration touches. Hammer speed is
  /// read as rising logarithmically with velocity between and beyond them, the relation
  /// measured on computer-controlled pianos. A digital piano has no hammer striking a string, so
  /// this is an EQUIVALENT hammer speed: how an acoustic action would have been moving for the
  /// same key speed. The mapping is an assumption, not Yamaha data, and it shifts with the
  /// piano's touch-sensitivity setting: leave that on Medium, never on Fixed.
  static const int midiSoftVelocity = 20, midiLoudVelocity = 110;

  static double midiHammerSpeed(int velocity) =>
      softHammerSpeed *
      math.pow(
        loudHammerSpeed / softHammerSpeed,
        (velocity - midiSoftVelocity) / (midiLoudVelocity - midiSoftVelocity),
      );

  /// A MIDI velocity as a level in dB relative to a hammer speed of 1 m/s.
  static double midiLevelDb(int velocity) => 20 * math.log(midiHammerSpeed(velocity)) / math.ln10;

  /// Measured loudness difference between the two calibration touches, and
  /// what the assumed hammer speeds predict (18 dB). A large mismatch means
  /// the calibration notes were not really soft or loud, or the tablet is
  /// applying automatic gain control.
  double? get measuredRangeDb => softDb != null && loudDb != null ? loudDb! - softDb! : null;
  static double get expectedRangeDb => 20 * math.log(loudHammerSpeed / softHammerSpeed) / math.ln10;

  // Level in dB that would correspond to a hammer speed of 1 m/s.
  double? get _referenceDb {
    if (_fixedReferenceDb != null) return _fixedReferenceDb;
    final refs = <double>[
      if (softDb != null) softDb! - 20 * math.log(softHammerSpeed) / math.ln10,
      if (loudDb != null) loudDb! - 20 * math.log(loudHammerSpeed) / math.ln10,
    ];
    return refs.isEmpty ? (_heardReferenceDb ?? fallbackReferenceDb) : refs.reduce((a, b) => a + b) / refs.length;
  }

  /// Hammer speed in m/s for a note of [levelDb], or null before calibration.
  /// Sound amplitude is proportional to hammer speed: 20 dB per tenfold.
  double? hammerSpeed(double levelDb) {
    final ref = _referenceDb;
    if (ref == null) return null;
    return (math.pow(10, (levelDb - ref) / 20).toDouble()).clamp(0.05, maxHammerSpeed);
  }

  /// Average force on the key over its travel, in newtons: the static
  /// down-weight plus the force that gives the action its kinetic energy,
  /// F = W + m v_key^2 / (2 d).
  double? keyForce(double levelDb) {
    final vh = hammerSpeed(levelDb);
    if (vh == null) return null;
    final vKey = vh / actionRatio;
    return downWeight + effectiveMass * vKey * vKey / (2 * keyTravel);
  }

  /// Musical dynamic for a hammer speed, for display.
  static String dynamic(double hammerSpeed) {
    const marks = ['ppp', 'pp', 'p', 'mp', 'mf', 'f', 'ff', 'fff'];
    const limits = [0.45, 0.7, 1.1, 1.6, 2.3, 3.2, 4.5];
    for (var i = 0; i < limits.length; i++) {
      if (hammerSpeed < limits[i]) return marks[i];
    }
    return marks.last;
  }
}
