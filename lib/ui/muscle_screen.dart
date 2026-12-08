import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../audio/audio_analyzer.dart';
import '../audio/force_model.dart';
import '../muscle/arm_figure.dart';
import '../muscle/hand_model.dart';
import '../muscle/muscle_engine.dart';
import '../muscle/synthetic_player.dart';
import '../services/pose_service.dart';
import 'muscle_painters.dart';
import 'theme.dart';

enum _Calibrating { no, soft, loud }

/// The whole app: camera picture with the tracked hands on the left, the two
/// arms with their muscles on the right, group bars underneath.
class MuscleScreen extends StatefulWidget {
  const MuscleScreen({super.key, this.model});

  /// The hand model, if already loaded (tests). Otherwise it is read from the app's assets.
  final HandModel? model;

  static const String modelAsset = 'assets/muscle/myohand.json';

  @override
  State<MuscleScreen> createState() => _MuscleScreenState();
}

class _MuscleScreenState extends State<MuscleScreen> with SingleTickerProviderStateMixin {
  static const int _calibrationNotes = 4;
  static const List<double> _scales = [0.08, 0.15, 0.30, 0.60];

  HandModel? _model;
  MuscleEngine? _engine;
  String? _loadError;
  AudioAnalyzer _analyser = AudioAnalyzer();

  // A microphone needs two calibration notes for a trustworthy force scale; until then a rough
  // reference keeps the picture alive. A MIDI piano reports key velocities, so it needs none.
  final ForceModel _micForce = ForceModel(fallbackReferenceDb: -24);
  final ForceModel _midiForce = ForceModel.midi();
  ForceModel get _force => (_demo || _midi) ? _midiForce : _micForce;

  bool _midi = false, _demo = false, _showSettings = false;
  bool _frontCamera = false, _swap = false, _fromBelow = false;

  // On Android hand tracking starts on the graphics chip, where it was first seen to work. The
  // iPad layer has not run yet, so it starts on the processor, the plainer path; Settings switches.
  bool _gpu = defaultTargetPlatform != TargetPlatform.iOS;
  bool _starting = true, _retriedOnCpu = false;
  int _cameraRate = 30, _sampleRate = 48000, _inputId = -1, _actualSampleRate = 0, _requestedFps = 0;
  double _gainDb = 0, _fullScale = 0.15, _aspect = 16 / 9, _cameraFps = 0, _trackRate = 0, _trackMs = 0;
  List<MidiInput> _pianos = const [];
  List<AudioInput> _inputs = const [];
  int _pianoId = -1;
  String _pianoName = '', _inputName = '', _delegate = '', _microphone = '', _lastNote = '';
  String? _error, _notice;
  _Calibrating _calibrating = _Calibrating.no;
  final List<double> _calibrationLevels = [];

  StreamSubscription<TrackingPacket>? _sub;
  StreamSubscription<AudioPacket>? _audioSub;
  StreamSubscription<MidiMessage>? _midiSub;

  // The painters repaint from [_tick] about thirty times a second; the few texts
  // that change rebuild from [_slow] four times a second. Nothing else rebuilds.
  final ValueNotifier<int> _tick = ValueNotifier(0);
  final ValueNotifier<int> _slow = ValueNotifier(0);
  late final Ticker _ticker;

  // The camera, the microphone and the MIDI piano are stamped by the tablet on one clock.
  // "Now" on that clock is the newest stamp seen plus the time since it arrived.
  final Stopwatch _wall = Stopwatch()..start();
  double _anchorNative = 0, _anchorWall = 0, _lastSolve = -1, _lastSlow = 0;
  bool _haveClock = false;
  int _frameCount = 0;
  double _rateMark = 0;

  SyntheticPlayer? _player;
  Duration? _demoStart;
  double _demoPrev = 0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    _midiSub = PoseService.midi.listen(_onMidi, onError: (Object _) {});
    _load();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _sub?.cancel();
    _audioSub?.cancel();
    _midiSub?.cancel();
    PoseService.closeMidi().catchError((Object _) {});
    PoseService.stop().catchError((Object _) {});
    _tick.dispose();
    _slow.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      _model = widget.model ?? HandModel.fromJson(await rootBundle.loadString(MuscleScreen.modelAsset));
    } catch (e) {
      if (mounted) setState(() => _loadError = 'The hand model could not be read (${MuscleScreen.modelAsset}): $e');
      return;
    }
    _newEngine();
    if (mounted) setState(() {});
    await _boot();
  }

  /// Starts afresh: nothing remembered about hands or notes.
  void _newEngine() {
    final model = _model;
    if (model == null) return;
    _engine = MuscleEngine(model, _force)
      ..swapHands = _swap
      ..cameraPicture = !_demo; // the made-up player's picture shows no keyboard to find
    _lastSolve = -1;
    _lastNote = '';
  }

  double _wallNow() => _wall.elapsedMicroseconds / 1e6;

  void _sync(double native) {
    final w = _wallNow();
    if (!_haveClock || native > _anchorNative + (w - _anchorWall)) {
      _anchorNative = native;
      _anchorWall = w;
      _haveClock = true;
    }
  }

  void _onTick(Duration elapsed) {
    final engine = _engine;
    if (engine == null) return;
    double now;
    if (_demo) {
      final player = _player;
      if (player == null) return;
      _demoStart ??= elapsed;
      now = (elapsed - _demoStart!).inMicroseconds / 1e6;
      engine.addFrame(now, [player.observe(1, now), player.observe(0, now)]);
      player.onsetsBetween(_demoPrev, now).forEach(engine.addNote);
      for (final r in player.releasesBetween(_demoPrev, now)) {
        engine.noteOff(r.$1, r.$2);
      }
      _demoPrev = now;
      _frameCount++;
    } else {
      if (!_haveClock) return;
      now = _anchorNative + (_wallNow() - _anchorWall);
    }
    for (final e in engine.matchNotes(now)) {
      _lastNote = e.label;
    }
    if (_lastSolve < 0 || now < _lastSolve || now - _lastSolve >= 1 / 31) {
      final dt = (_lastSolve < 0 || now < _lastSolve) ? 1 / 30 : now - _lastSolve;
      engine.solve(now, dt);
      _lastSolve = now;
      _tick.value++;
    }
    final w = _wallNow();
    if (w - _rateMark >= 1) {
      _trackRate = _frameCount / (w - _rateMark);
      _frameCount = 0;
      _rateMark = w;
    }
    if (w - _lastSlow >= 0.25) {
      _lastSlow = w;
      _slow.value++;
    }
  }

  /// Shows a passing remark over the picture for a few seconds.
  void _remark(String? text) {
    if (!mounted) return;
    setState(() => _notice = text);
    if (text == null) return;
    Future<void>.delayed(const Duration(seconds: 9), () {
      if (mounted && _notice == text) setState(() => _notice = null);
    });
  }

  Future<void> _boot() async {
    try {
      final access = await PoseService.requestAccess();
      if (!mounted) return;
      if (!access.camera) {
        setState(() {
          _starting = false;
          _error = 'Camera access was not granted. Allow the camera for this app in Settings > Apps, then try again. '
              'To try the app without a camera, run the demo.';
        });
        return;
      }
      await _startCamera();
      if (!_midi && !access.microphone) {
        _remark(
            'Microphone access was not granted, so notes are not heard. Use a MIDI piano, or allow the microphone.');
      }
    } on MissingPluginException {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = 'The native camera layer is missing. Finish the setup steps in the README, or run the demo.';
      });
    }
  }

  Future<void> _startCamera() async {
    await _sub?.cancel();
    await _audioSub?.cancel();
    _newEngine();
    _haveClock = false;
    _trackMs = 0;
    _analyser = AudioAnalyzer(sampleRate: _sampleRate, gainDb: _gainDb);
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      final info = await PoseService.start(
        frontCamera: _frontCamera,
        gpu: _gpu,
        cameraFps: _cameraRate,
        audio: !_midi, // the microphone is opened only when it supplies the notes
        sampleRate: _sampleRate,
        inputId: _inputId,
      );
      _sub = PoseService.frames.listen(_onPacket, onError: _onTrackerError);
      if (info.microphone.isNotEmpty) _audioSub = PoseService.audio.listen(_onAudio, onError: (Object _) {});
      if (!mounted) return;
      String? remark;
      setState(() {
        _starting = false;
        _delegate = info.delegate;
        _microphone = info.microphone;
        _inputName = info.input;
        _actualSampleRate = info.sampleRate;
        _requestedFps = info.requestedFps;
        if (_gpu && info.delegate != 'GPU') {
          _gpu = false;
          remark = 'The graphics chip could not run hand tracking, so it is running on the processor.';
        }
        if (_cameraRate != 30 && info.requestedFps == 0) {
          remark = 'The camera did not list its frame rates, so it is running at its default rate.';
        } else if (_cameraRate == 60 && info.requestedFps < 60) {
          remark = 'This camera does not offer 60 frames a second in this mode; it was asked for ${info.requestedFps}.';
        }
        if (info.sampleRate != 0 && info.sampleRate != _sampleRate) {
          remark = 'This microphone does not offer ${_khz(_sampleRate)}; it is running at ${_khz(info.sampleRate)}.';
        }
        if (_inputId >= 0 && info.microphone.isNotEmpty && info.input == 'Default input') {
          remark = 'That microphone could not be selected, so the tablet is using its default input.';
        }
      });
      _remark(remark);
    } on PlatformException catch (e) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = 'Hand tracking could not start. Check that assets/models/hand_landmarker.task is in place. '
            '(${e.message ?? e.code})';
      });
    }
  }

  void _onTrackerError(Object error) {
    // A graphics-chip failure can surface on the first frame rather than at start-up: fall back once.
    if (_gpu && !_retriedOnCpu) {
      _retriedOnCpu = true;
      _gpu = false;
      _startCamera();
      return;
    }
    if (mounted) setState(() => _error = 'Hand tracking stopped: $error');
  }

  void _onPacket(TrackingPacket p) {
    if (_demo) return;
    if ((p.aspect - _aspect).abs() > 0.01 && mounted) setState(() => _aspect = p.aspect);
    _cameraFps = p.cameraFps;
    _frameCount++;
    if (p.latencyMs > 0) _trackMs = _trackMs <= 0 ? p.latencyMs : _trackMs + 0.15 * (p.latencyMs - _trackMs);
    _sync(p.t);
    _engine?.addFrame(p.t, p.hands);
  }

  void _onAudio(AudioPacket p) {
    if (_demo) return;
    if (p.sampleRate != _analyser.sampleRate) _analyser = AudioAnalyzer(sampleRate: p.sampleRate, gainDb: _gainDb);
    _sync(p.t + p.samples.length / p.sampleRate);
    final onsets = _analyser.addSamples(p.samples, p.t);
    if (_midi) return; // the MIDI piano supplies the notes; the microphone only feeds the level meter
    for (final o in onsets) {
      if (_calibrating == _Calibrating.no) {
        _engine?.addNote(o);
        continue;
      }
      _calibrationLevels.add(o.levelDb);
      if (_calibrationLevels.length < _calibrationNotes) continue;
      final sorted = List<double>.of(_calibrationLevels)..sort();
      final level = 0.5 * (sorted[sorted.length ~/ 2 - 1] + sorted[sorted.length ~/ 2]);
      _calibrationLevels.clear();
      if (!mounted) return;
      setState(() {
        if (_calibrating == _Calibrating.soft) {
          _micForce.softDb = level;
          _calibrating = _Calibrating.loud;
        } else {
          _micForce.loudDb = level;
          _calibrating = _Calibrating.no;
        }
      });
    }
  }

  /// A key pressed or released on the MIDI piano, or a piano plugged in or pulled out.
  void _onMidi(MidiMessage m) {
    switch (m.kind) {
      case MidiKind.devicesChanged:
        _findPianos(connect: _midi);
      case MidiKind.noteOn:
        if (_midi && !_demo) {
          _sync(m.t);
          _engine?.addNote(NoteOnset.midi(m.t, m.key, m.value));
        }
      case MidiKind.noteOff:
        if (_midi && !_demo) {
          _sync(m.t);
          _engine?.noteOff(m.key, m.t);
        }
      case MidiKind.pedal:
        break; // received, not used
    }
  }

  Future<void> _findPianos({bool connect = false}) async {
    try {
      final found = await PoseService.midiInputs();
      if (!mounted) return;
      setState(() {
        _pianos = found;
        if (!found.any((p) => p.id == _pianoId)) {
          _pianoId = -1;
          _pianoName = '';
        }
      });
      if (connect && _pianoName.isEmpty && found.isNotEmpty) await _connectPiano(found.first);
    } on MissingPluginException {
      // No native layer: nothing to list.
    }
  }

  Future<void> _connectPiano(MidiInput piano) async {
    final ok = await PoseService.openMidi(piano.id);
    if (!mounted) return;
    setState(() {
      _pianoId = ok ? piano.id : -1;
      _pianoName = ok ? piano.name : '';
    });
    if (!ok) _remark('Could not open ${piano.name}. Unplug it, plug it in again and look for pianos.');
  }

  /// Switches the note source between the microphone and a MIDI piano. With a MIDI piano the
  /// microphone is not opened at all.
  Future<void> _setMidi(bool on) async {
    setState(() {
      _midi = on;
      _calibrating = _Calibrating.no;
    });
    if (!_demo) await _startCamera();
    if (on) {
      await _findPianos(connect: true);
      if (mounted && _pianoName.isEmpty) {
        _remark('No MIDI piano found. Connect its USB TO HOST socket to the tablet, then look for pianos.');
      }
    } else {
      try {
        await PoseService.closeMidi();
      } on MissingPluginException {
        // nothing to close
      }
      if (mounted) {
        setState(() {
          _pianoId = -1;
          _pianoName = '';
        });
      }
    }
  }

  static String _khz(int rate) => '${fmtNum(rate / 1000, rate % 1000 == 0 ? 0 : 1)} kHz';

  Future<void> _findInputs() async {
    try {
      final found = await PoseService.audioInputs();
      if (mounted) setState(() => _inputs = found);
    } on MissingPluginException {
      // No native layer: nothing to list.
    }
  }

  /// A different microphone hears the piano at a different level, so the loudness scale
  /// measured with the old one no longer applies.
  void _chooseInput(int id) {
    if (id == _inputId) return;
    final hadScale = _micForce.isCalibrated;
    _micForce
      ..softDb = null
      ..loudDb = null
      ..forgetHeard();
    _restartWith(() => _inputId = id);
    if (hadScale) _remark('Microphone changed: calibrate loudness again before reading forces.');
  }

  void _setGain(double db) {
    final v = db.clamp(AudioConfig.minGainDb, AudioConfig.maxGainDb).toDouble();
    setState(() => _gainDb = v);
    _analyser.gainDb = v;
  }

  void _calibrate() {
    setState(() {
      _calibrationLevels.clear();
      if (_calibrating == _Calibrating.no) {
        _micForce
          ..softDb = null
          ..loudDb = null;
        _calibrating = _Calibrating.soft;
      } else {
        _calibrating = _Calibrating.no; // cancel
      }
    });
  }

  Future<void> _setDemo(bool on) async {
    setState(() {
      _demo = on;
      _error = null;
      _notice = null;
      _calibrating = _Calibrating.no;
      if (on) _aspect = 16 / 9;
      _newEngine(); // inside setState: the painters must be rebuilt around the new engine
    });
    if (on) {
      await _sub?.cancel();
      await _audioSub?.cancel();
      _sub = null;
      _audioSub = null;
      try {
        await PoseService.stop();
      } on MissingPluginException {
        // No native layer (e.g. running on a desktop): the demo needs none.
      }
      _player = SyntheticPlayer(_model!, demoScore(length: 3600));
      _demoStart = null;
      _demoPrev = 0;
    } else {
      _player = null;
      await _boot();
    }
  }

  void _restartWith(VoidCallback change) {
    setState(change);
    _retriedOnCpu = false;
    if (!_demo) _startCamera();
  }

  void _setSwap(bool v) {
    setState(() => _swap = v);
    _engine?.swapHands = v;
  }

  // ------------------------------------------------------------------ screen

  @override
  Widget build(BuildContext context) {
    final engine = _engine;
    if (engine == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_loadError ?? 'Loading the hand model…', textAlign: TextAlign.center),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _topBar(),
          const SizedBox(height: 10),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 10, child: Center(child: _stage(engine))),
                const SizedBox(width: 12),
                Expanded(flex: 11, child: _showSettings ? _settings() : _figure(engine)),
              ],
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 196,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var side = 0; side < 2; side++) ...[
                  if (side == 1) const SizedBox(width: 12),
                  Expanded(
                    child: Panel(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: BarsPainter(engine: engine, side: side, fullScale: _fullScale, repaint: _tick),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),
          ValueListenableBuilder<int>(
            valueListenable: _slow,
            builder: (_, __, ___) => Text(_status(engine),
                maxLines: 2, overflow: TextOverflow.ellipsis, style: kMuted.copyWith(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  /// Two lines at most, the most telling figures first.
  String _status(MuscleEngine engine) {
    final notes = engine.notes;
    final matched = 'notes to a finger: ${notes.matched}'
        '${notes.placed > 0 ? ' (${notes.placed} by place)' : ''}, unmatched ${notes.unmatched}';
    final parts = <String>[
      if (_demo) ...[
        'made-up player',
        matched,
      ] else ...[
        'tracking ${fmtNum(_trackRate)} a second'
            '${_trackMs > 0 ? ', ${fmtNum(_trackMs)} ms a frame' : ''}'
            '${_delegate.isEmpty ? '' : ', ${_delegate == 'GPU' ? 'graphics chip' : 'processor'}'}',
        matched,
        notes.keyboard.known ? 'keys found' : 'keys not found yet',
        'camera ${fmtNum(_cameraFps)} frames/s',
        if (_midi)
          _pianoName.isEmpty ? 'no MIDI piano connected' : 'MIDI: $_pianoName'
        else if (_microphone.isEmpty)
          'no microphone'
        else
          _micForce.softDb != null && _micForce.loudDb != null
              ? 'microphone calibrated'
              : 'microphone not calibrated: forces are a rough guide',
      ],
      'version $kVersion',
    ];
    return parts.join('  ·  ');
  }

  Widget _topBar() {
    return SizedBox(
      height: 46,
      child: Row(
        children: [
          const Text('DPmuscle', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, color: Palette.ink)),
          const SizedBox(width: 12),
          const Text('estimated muscle load while you play', style: TextStyle(fontSize: 14, color: Palette.brass)),
          const SizedBox(width: 20),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: _slow,
              builder: (_, __, ___) => Text(
                _lastNote.isEmpty ? '' : 'last note:  $_lastNote',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: kBody.copyWith(fontFeatures: kTabular),
              ),
            ),
          ),
          Btn(
            label: _demo ? 'Use the camera' : 'Demo',
            onTap: () => _setDemo(!_demo),
            kind: _demo ? BtnKind.primary : BtnKind.plain,
          ),
          const SizedBox(width: 8),
          Btn(
            label: _showSettings ? 'Close settings' : 'Settings',
            onTap: () {
              setState(() => _showSettings = !_showSettings);
              if (_showSettings) {
                _findInputs();
                _findPianos();
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _stage(MuscleEngine engine) {
    final String? message = _error ??
        ((_starting && !_demo)
            ? 'Starting hand tracking…'
            : switch (_calibrating) {
                _Calibrating.soft => 'Calibration, step 1 of 2. Play one note as softly as you can and still hear it, '
                    '$_calibrationNotes times, leaving a second between notes. '
                    'Heard ${_calibrationLevels.length} of $_calibrationNotes.',
                _Calibrating.loud => 'Calibration, step 2 of 2. Now play one note as loudly as is comfortable, '
                    '$_calibrationNotes times. Heard ${_calibrationLevels.length} of $_calibrationNotes.',
                _Calibrating.no => _notice,
              });
    return AspectRatio(
      aspectRatio: _aspect,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: ColoredBox(
          color: Palette.stage,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_demo)
                const Align(
                  alignment: Alignment.topLeft,
                  child: Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('Made-up player (no camera)', style: kMuted),
                  ),
                )
              else if (_error == null)
                // The native preview view handles rotation, cropping and front-camera
                // mirroring itself, so the picture and the skeleton share one frame.
                if (defaultTargetPlatform == TargetPlatform.iOS)
                  const UiKitView(viewType: PoseService.previewViewType)
                else
                  const AndroidView(viewType: PoseService.previewViewType),
              RepaintBoundary(
                child: CustomPaint(
                  painter: HandOverlayPainter(engine: engine, mirror: _frontCamera && !_demo, repaint: _tick),
                ),
              ),
              if (message != null)
                Positioned(
                  left: 12,
                  top: 12,
                  right: 12,
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: AccentBox(
                        accent: _error != null ? Palette.red : Palette.felt,
                        fill: Palette.scrim,
                        radius: 8,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(message),
                            if (_error != null) ...[
                              const SizedBox(height: 10),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Btn(label: 'Try again', onTap: _boot),
                                  const SizedBox(width: 8),
                                  Btn(label: 'Run demo', onTap: () => _setDemo(true)),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  ArmFigure? _arms;
  ArmFigure _figureOf(MuscleEngine engine) => _arms ??= ArmFigure(engine.model);

  /// The two arms with their muscles.
  Widget _figure(MuscleEngine engine) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: ColoredBox(
        color: Palette.stage,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 34, 8, 54),
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: ArmsPainter(
                    engine: engine,
                    figure: _figureOf(engine),
                    fromBelow: _fromBelow,
                    fullScale: _fullScale,
                    repaint: _tick,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 12,
              top: 10,
              child: Text(
                _fromBelow ? 'palm side: the flexors' : 'back of the hand: the extensors',
                style: kMuted,
              ),
            ),
            Positioned(
              right: 12,
              top: 10,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('rest', style: kMuted),
                  const SizedBox(width: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: const SizedBox(width: 110, height: 9, child: CustomPaint(painter: ScalePainter())),
                  ),
                  const SizedBox(width: 6),
                  Text('${fmtNum(_fullScale * 100)}% of the muscle’s peak force', style: kMuted),
                ],
              ),
            ),
            const Positioned(left: 12, bottom: 16, child: Text('LEFT', style: kMuted)),
            const Positioned(right: 12, bottom: 16, child: Text('RIGHT', style: kMuted)),
            Positioned(
              left: 0,
              right: 0,
              bottom: 6,
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Segmented<bool>(
                      value: _fromBelow,
                      options: const {false: 'From above', true: 'Palm side'},
                      onChanged: (v) => setState(() => _fromBelow = v),
                    ),
                    const SizedBox(width: 8),
                    Btn(
                      label: 'Scale ${fmtNum(_fullScale * 100)}%',
                      onTap: () => setState(() {
                        _fullScale = _scales[(_scales.indexOf(_fullScale) + 1) % _scales.length];
                      }),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, Widget child) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(width: 132, child: Text(label, style: kMuted)),
            Expanded(child: Align(alignment: Alignment.centerLeft, child: child)),
          ],
        ),
      );

  /// Note source, camera and display settings, shown in place of the arms.
  Widget _settings() {
    final calibrated = _micForce.softDb != null && _micForce.loudDb != null;
    return Panel(
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Notes', style: kTitle),
            const SizedBox(height: 8),
            _row(
              'Notes come from',
              Segmented<bool>(
                value: _midi,
                options: const {false: 'Microphone', true: 'MIDI piano'},
                onChanged: (v) => _setMidi(v),
                enabled: !_demo,
              ),
            ),
            if (_midi) ...[
              _row(
                'Piano',
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final p in _pianos)
                      Btn(
                        label: p.name,
                        kind: p.id == _pianoId ? BtnKind.primary : BtnKind.plain,
                        onTap: () => _connectPiano(p),
                      ),
                    Btn(label: 'Look for pianos', onTap: () => _findPianos(connect: true)),
                  ],
                ),
              ),
              const Text(
                'A MIDI piano reports every key, its time and how fast it went down, so no calibration is '
                'needed and the microphone is switched off. You can turn the piano’s own sound down. Leave '
                'its touch setting on Medium.',
                style: kMuted,
              ),
            ] else ...[
              _row(
                'Microphone',
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    Btn(
                      label: 'Tablet’s choice',
                      kind: _inputId < 0 ? BtnKind.primary : BtnKind.plain,
                      onTap: () => _chooseInput(-1),
                    ),
                    for (final i in _inputs)
                      Btn(
                        label: i.name,
                        kind: i.id == _inputId ? BtnKind.primary : BtnKind.plain,
                        onTap: () => _chooseInput(i.id),
                      ),
                    Btn(label: 'Look again', onTap: _findInputs),
                  ],
                ),
              ),
              _row(
                'Sampling',
                Segmented<int>(
                  value: _sampleRate,
                  options: {for (final r in AudioConfig.sampleRates) r: _khz(r)},
                  onChanged: (v) => _restartWith(() => _sampleRate = v),
                  enabled: !_demo,
                ),
              ),
              _row(
                'Gain',
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Btn(label: '− 3 dB', onTap: () => _setGain(_gainDb - 3)),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 64,
                      child: Text(
                        '${_gainDb > 0 ? '+' : ''}${fmtNum(_gainDb)} dB',
                        textAlign: TextAlign.center,
                        style: kBody.copyWith(fontFeatures: kTabular),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Btn(label: '+ 3 dB', onTap: () => _setGain(_gainDb + 3)),
                    const SizedBox(width: 14),
                    ValueListenableBuilder<int>(
                      valueListenable: _slow,
                      builder: (_, __, ___) => Text(
                        _analyser.clipping ? 'too loud: lower the gain' : 'level ${fmtNum(_analyser.inputDb)} dB',
                        style: _analyser.clipping ? kBody.copyWith(color: Palette.red) : kMuted,
                      ),
                    ),
                  ],
                ),
              ),
              _row(
                'Force scale',
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Btn(
                      label:
                          _calibrating == _Calibrating.no ? (calibrated ? 'Calibrate again' : 'Calibrate') : 'Cancel',
                      kind: calibrated || _calibrating != _Calibrating.no ? BtnKind.plain : BtnKind.primary,
                      onTap: _calibrate,
                      enabled: !_demo,
                    ),
                    const SizedBox(width: 12),
                    Text(calibrated ? 'calibrated' : 'not calibrated: forces are a rough guide', style: kMuted),
                  ],
                ),
              ),
              Text(
                'Calibration asks for four soft notes, then four loud ones.'
                '${_microphone.isEmpty ? '' : ' Listening through: ${_inputName.isEmpty ? 'default input' : _inputName}'
                    '${_actualSampleRate == 0 ? '' : ' at ${_khz(_actualSampleRate)}'} ($_microphone).'}',
                style: kMuted,
              ),
            ],
            const SizedBox(height: 18),
            const Text('Camera', style: kTitle),
            const SizedBox(height: 8),
            _row(
              'Camera',
              Segmented<bool>(
                value: _frontCamera,
                options: const {false: 'Back', true: 'Front'},
                onChanged: (v) => _restartWith(() => _frontCamera = v),
                enabled: !_demo,
              ),
            ),
            _row(
              'Frames a second',
              Segmented<int>(
                value: _cameraRate,
                options: const {30: '30', 60: '60', 0: 'Fastest'},
                onChanged: (v) => _restartWith(() => _cameraRate = v),
                enabled: !_demo,
              ),
            ),
            _row(
              'Hand tracking on',
              Segmented<bool>(
                value: _gpu,
                options: const {true: 'Graphics chip', false: 'Processor'},
                onChanged: (v) => _restartWith(() => _gpu = v),
                enabled: !_demo,
              ),
            ),
            _row('Hands', Toggle(label: 'Swap left and right', value: _swap, onChanged: _setSwap)),
            Text(
              'Place the tablet to the side of or in front of the keyboard, looking down at an angle, so that the '
              'camera sees the fingers bend. Straight overhead is the worst view. Keep it still: after about '
              'twenty single notes the program knows where the keys are in the picture, and loses that if the '
              'tablet moves.'
              '${_requestedFps > 0 ? ' The camera was asked for $_requestedFps frames a second.' : ''}',
              style: kMuted,
            ),
            const SizedBox(height: 8),
            const Text(
              'A note is given to the finger that went down as it sounded and, once the keys have been found, '
              'that sits over the key. The fewer frames a second the tracker manages (the status line shows the '
              'number), the more notes go unmatched or to a neighbouring finger. Try both settings of '
              '"Hand tracking on" and keep the faster one.',
              style: kMuted,
            ),
            const SizedBox(height: 18),
            const Text('What the picture means', style: kTitle),
            const SizedBox(height: 8),
            const Text(
              'The colours show which muscles the finger posture and the key force REQUIRE, with the least total '
              'effort, in a generic adult hand (the MyoSuite hand model). A muscle’s load is its force as a share of '
              'the most force it can produce. Tension is invisible: a tense player and a relaxed one playing the '
              'same notes look the same. The wrist is drawn straight. It is an illustration, not a measurement.',
              style: kMuted,
            ),
          ],
        ),
      ),
    );
  }
}
