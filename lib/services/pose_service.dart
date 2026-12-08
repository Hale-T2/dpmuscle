import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../muscle/muscle_engine.dart';

/// One camera frame's tracking result, as sent by the native layer (MainActivity.kt on Android,
/// the dpmuscle_ios plugin on the iPad).
class TrackingPacket {
  TrackingPacket(this.t, this.latencyMs, this.aspect, this.cameraFps, this.hands);

  /// Capture time of the frame in seconds, on the same clock as [AudioPacket.t].
  /// The engine uses real timestamps, never an assumed frame rate, so dropped
  /// frames do not distort speeds.
  final double t;
  final double latencyMs;
  final double aspect; // width / height of the upright analysis image
  final double cameraFps; // frames the camera delivered per second, before any were skipped
  final List<HandObservation> hands;
}

/// 20 ms of microphone sound.
class AudioPacket {
  AudioPacket(this.t, this.sampleRate, this.samples);
  final double t; // capture time of the first sample, seconds
  final int sampleRate;
  final Float32List samples; // -1 .. 1
}

class Access {
  const Access(this.camera, this.microphone);
  final bool camera, microphone;
}

/// A microphone the tablet can record from.
class AudioInput {
  const AudioInput(this.id, this.name, this.external, this.rates);
  final int id;
  final String name; // e.g. 'Built-in microphone (bottom)', 'USB microphone: Scarlett Solo'
  final bool external;
  final List<int> rates; // sample rates it advertises; empty means any
}

/// A MIDI device that sends notes to the tablet, such as a digital piano.
class MidiInput {
  const MidiInput(this.id, this.name);
  final int id;
  final String name;
}

enum MidiKind { noteOn, noteOff, pedal, devicesChanged }

/// One message from the MIDI piano, stamped on the same clock as the camera frames.
class MidiMessage {
  const MidiMessage(this.kind, this.t, this.key, this.value);
  final MidiKind kind;
  final double t;
  final int key; // MIDI note number, 60 = middle C
  final int value; // key velocity 1..127 for a note-on, pedal position 0..127 for the pedal
}

class TrackerInfo {
  const TrackerInfo(this.delegate, this.microphone, this.input, this.sampleRate, this.requestedFps);
  final String delegate; // 'GPU' or 'CPU': what is actually running
  final String
      microphone; // audio source in use ('unprocessed', 'voice recognition', 'measurement mode'), empty if none
  final String input; // the microphone in use, 'Default input' when the tablet chose
  final int sampleRate; // sample rate actually running, 0 if no sound
  final int requestedFps; // frame rate asked of the camera, 0 if it offered no choice
}

/// Thin wrapper around the platform channels. Landmarks cross the channel as
/// one packed Float64List per frame (126 numbers per hand) and sound as raw
/// 16-bit PCM, instead of nested lists of boxed numbers.
class PoseService {
  static const MethodChannel _control = MethodChannel('dpmuscle/control');
  static const EventChannel _frames = EventChannel('dpmuscle/frames');
  static const EventChannel _audio = EventChannel('dpmuscle/audio');
  static const EventChannel _midi = EventChannel('dpmuscle/midi');

  /// Identifier of the native camera preview view.
  static const String previewViewType = 'dpmuscle/preview';

  /// Asks for the camera and the microphone. The microphone is optional.
  static Future<Access> requestAccess() async {
    final res = await _control.invokeMapMethod<String, Object?>('requestAccess');
    return Access(res?['camera'] as bool? ?? false, res?['microphone'] as bool? ?? false);
  }

  static Future<TrackerInfo> start({
    required bool frontCamera,
    required bool gpu,
    required int cameraFps, // 30, 60, or 0 for the fastest the camera offers
    required bool audio,
    required int sampleRate,
    required int inputId, // from [audioInputs], or -1 to let the tablet choose
  }) async {
    final res = await _control.invokeMapMethod<String, Object?>('start', {
      'front': frontCamera,
      'gpu': gpu,
      'forearm': false, // DPmuscle does not track the forearm
      'cameraFps': cameraFps,
      'audio': audio,
      'sampleRate': sampleRate,
      'inputId': inputId,
    });
    return TrackerInfo(
      res?['delegate'] as String? ?? '?',
      res?['microphone'] as String? ?? '',
      res?['input'] as String? ?? '',
      (res?['sampleRate'] as num?)?.toInt() ?? 0,
      (res?['requestedFps'] as num?)?.toInt() ?? 0,
    );
  }

  /// Microphones available right now. Call again after plugging one in.
  static Future<List<AudioInput>> audioInputs() async {
    final list = await _control.invokeListMethod<Object?>('audioInputs') ?? const [];
    return [
      for (final e in list.whereType<Map<Object?, Object?>>())
        AudioInput((e['id'] as num).toInt(), e['name'] as String? ?? 'Microphone', e['external'] as bool? ?? false, [
          for (final r in (e['rates'] as List<Object?>? ?? const [])) (r as num).toInt(),
        ]),
    ];
  }

  static Future<void> stop() => _control.invokeMethod<void>('stop');

  /// MIDI pianos connected right now.
  static Future<List<MidiInput>> midiInputs() async {
    final list = await _control.invokeListMethod<Object?>('midiInputs') ?? const [];
    return [
      for (final e in list.whereType<Map<Object?, Object?>>())
        MidiInput((e['id'] as num).toInt(), e['name'] as String? ?? 'MIDI device'),
    ];
  }

  static Future<bool> openMidi(int id) async => await _control.invokeMethod<bool>('openMidi', {'id': id}) ?? false;
  static Future<void> closeMidi() => _control.invokeMethod<void>('closeMidi');

  static Stream<MidiMessage> get midi => _midi.receiveBroadcastStream().map((dynamic event) {
        final m = event as Map<Object?, Object?>;
        final t = (m['t'] as num?)?.toDouble() ?? 0;
        switch (m['type']) {
          case 'note':
            final on = m['on'] as bool? ?? false;
            return MidiMessage(
              on ? MidiKind.noteOn : MidiKind.noteOff,
              t,
              (m['key'] as num).toInt(),
              (m['velocity'] as num).toInt(),
            );
          case 'pedal':
            return MidiMessage(MidiKind.pedal, t, 0, (m['value'] as num).toInt());
          default:
            return const MidiMessage(MidiKind.devicesChanged, 0, 0, 0);
        }
      });

  static Stream<TrackingPacket> get frames => _frames.receiveBroadcastStream().map(_parseFrame);
  static Stream<AudioPacket> get audio => _audio.receiveBroadcastStream().map(_parseAudio);

  static TrackingPacket _parseFrame(dynamic event) {
    final m = event as Map<Object?, Object?>;
    final n = (m['n'] as num).toInt();
    final data = m['data'] as Float64List;
    final hands = <HandObservation>[
      for (var i = 0; i < n; i++)
        HandObservation(
          Float64List.sublistView(data, i * 126, i * 126 + 63),
          Float64List.sublistView(data, i * 126 + 63, i * 126 + 126),
        ),
    ];
    final w = (m['w'] as num).toDouble(), h = (m['h'] as num).toDouble();
    return TrackingPacket(
      (m['t'] as num).toDouble(),
      (m['ms'] as num).toDouble(),
      h > 0 ? w / h : 16 / 9,
      (m['cameraFps'] as num?)?.toDouble() ?? 0,
      hands,
    );
  }

  static AudioPacket _parseAudio(dynamic event) {
    final m = event as Map<Object?, Object?>;
    final bytes = m['pcm'] as Uint8List;
    final view = ByteData.sublistView(bytes);
    final samples = Float32List(bytes.length ~/ 2);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = view.getInt16(i * 2, Endian.little) / 32768;
    }
    return AudioPacket((m['t'] as num).toDouble(), (m['rate'] as num).toInt(), samples);
  }
}
