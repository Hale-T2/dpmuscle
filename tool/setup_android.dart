// One-time Android setup. Run from the project root, after `flutter create`:
//
//   dart tool/setup_android.dart            (add --no-download to skip the model files)
//
// `flutter create` generates Gradle files that differ between Flutter versions,
// so this script edits the generated files in place instead of replacing them:
//   1. android/app/build.gradle(.kts): minSdk 26, keep *.task files uncompressed,
//      no code shrinking in release, CameraX + MediaPipe dependencies
//   2. AndroidManifest.xml: camera and microphone permissions, app name (no INTERNET permission)
//   3. installs native/android/MainActivity.kt under the project's own package
//   4. downloads the hand-tracking model into assets/models/
// It is safe to run more than once.
import 'dart:io';

const String marker = 'dpmuscle setup';
const Map<String, String> models = {
  'hand_landmarker.task':
      'https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task',
};

Never fail(String message) {
  stderr.writeln('setup_android: $message');
  exit(1);
}

String patchGradle(String g, {required bool kts}) {
  if (g.contains(marker)) return g;

  // 1. minSdk 26 (MediaPipe Tasks and the APIs used in MainActivity.kt)
  final minSdk = RegExp(r'^(\s*)minSdk(?:Version)?\b[^\n]*$', multiLine: true);
  final m = minSdk.firstMatch(g);
  if (m == null) fail('could not find the minSdk line in the app Gradle file.');
  final usesFlutterValue = m.group(0)!.contains('flutter.minSdkVersion');
  final value =
      !usesFlutterValue ? '26' : (kts ? 'maxOf(flutter.minSdkVersion, 26)' : 'Math.max(flutter.minSdkVersion, 26)');
  g = g.replaceRange(m.start, m.end, '${m.group(1)}minSdk = $value // $marker');

  // 2. MediaPipe memory-maps the model, so *.task assets must not be compressed
  final android = RegExp(r'^android\s*\{[^\n]*\n', multiLine: true).firstMatch(g);
  if (android == null) fail('could not find the android { } block in the app Gradle file.');
  final noCompress = kts
      ? '    androidResources {\n        noCompress += listOf("task")\n    }\n\n'
      : "    androidResources {\n        noCompress 'task'\n    }\n\n";
  g = g.replaceRange(android.end, android.end, noCompress);

  // 3. MediaPipe is not compatible with code shrinking unless extra keep rules are added
  final release = RegExp(r'buildTypes\s*\{[\s\S]*?release\s*\{[^\n]*\n').firstMatch(g);
  if (release != null) {
    final shrink = kts
        ? '            isMinifyEnabled = false\n            isShrinkResources = false\n'
        : '            minifyEnabled false\n            shrinkResources false\n';
    g = g.replaceRange(release.end, release.end, shrink);
  } else {
    stdout.writeln('  note: no release build type found; if a release build crashes at start, disable minify.');
  }

  // 4. Native libraries
  return '${g.trimRight()}\n\n// $marker\ndependencies {\n'
      '    implementation("androidx.camera:camera-core:1.4.1")\n'
      '    implementation("androidx.camera:camera-camera2:1.4.1")\n'
      '    implementation("androidx.camera:camera-lifecycle:1.4.1")\n'
      '    implementation("androidx.camera:camera-view:1.4.1")\n'
      '    implementation("com.google.mediapipe:tasks-vision:0.10.14")\n'
      '}\n';
}

String patchManifest(String x) {
  // Each line is added only if it is missing, so the script also upgrades an older project.
  const wanted = {
    'android.hardware.camera.any':
        '    <uses-feature android:name="android.hardware.camera.any" android:required="true" />',
    'android.hardware.microphone':
        '    <uses-feature android:name="android.hardware.microphone" android:required="false" />',
    'android.permission.CAMERA': '    <uses-permission android:name="android.permission.CAMERA" />',
    'android.permission.RECORD_AUDIO': '    <uses-permission android:name="android.permission.RECORD_AUDIO" />',
    'android.software.midi': '    <uses-feature android:name="android.software.midi" android:required="false" />',
  };
  final lines = [
    for (final e in wanted.entries)
      if (!x.contains(e.key)) e.value,
  ];
  if (lines.isNotEmpty) {
    final app = x.indexOf('<application');
    if (app < 0) fail('could not find <application> in AndroidManifest.xml.');
    final lineStart = x.lastIndexOf('\n', app) + 1;
    x = x.replaceRange(
      lineStart,
      lineStart,
      '    <!-- $marker: camera, microphone and MIDI only. There is deliberately no INTERNET permission here. -->\n'
      '${lines.join('\n')}\n\n',
    );
  }
  return x.replaceFirst(RegExp(r'android:label="[^"]*"'), 'android:label="DPmuscle"');
}

Future<void> main(List<String> args) async {
  final kts = File('android/app/build.gradle.kts'), groovy = File('android/app/build.gradle');
  final gradle = kts.existsSync() ? kts : groovy;
  if (!gradle.existsSync()) {
    fail(
      'android/app/build.gradle(.kts) not found. Run this from the project root after\n'
      '  flutter create --org com.tubitak --platforms=android .',
    );
  }
  final source = File('native/android/MainActivity.kt');
  if (!source.existsSync()) fail('native/android/MainActivity.kt is missing.');

  // Gradle
  var g = gradle.readAsStringSync();
  final namespace = RegExp('''(?:namespace|applicationId)\\s*=?\\s*["']([^"']+)["']''').firstMatch(g)?.group(1);
  if (namespace == null) fail('could not read the namespace from ${gradle.path}.');
  final patched = patchGradle(g, kts: gradle == kts);
  if (patched != g) gradle.writeAsStringSync(patched);
  stdout.writeln('${patched != g ? 'patched ' : 'already set up: '}${gradle.path}');

  // Manifest
  final manifest = File('android/app/src/main/AndroidManifest.xml');
  if (!manifest.existsSync()) fail('${manifest.path} not found.');
  manifest.writeAsStringSync(patchManifest(manifest.readAsStringSync()));
  stdout.writeln('patched ${manifest.path}');

  // MainActivity: remove the generated one, install ours under the project's package
  for (final root in ['android/app/src/main/kotlin', 'android/app/src/main/java']) {
    final dir = Directory(root);
    if (!dir.existsSync()) continue;
    for (final f in dir.listSync(recursive: true).whereType<File>()) {
      final name = f.uri.pathSegments.last;
      if (name == 'MainActivity.kt' || name == 'MainActivity.java') f.deleteSync();
    }
  }
  final target = File('android/app/src/main/kotlin/${namespace.replaceAll('.', '/')}/MainActivity.kt');
  target.parent.createSync(recursive: true);
  target.writeAsStringSync(
    source.readAsStringSync().replaceFirst(RegExp(r'^package [^\n]*', multiLine: true), 'package $namespace'),
  );
  stdout.writeln('installed ${target.path}');

  // Models
  final dir = Directory('assets/models')..createSync(recursive: true);
  var missing = 0;
  for (final e in models.entries) {
    final file = File('${dir.path}/${e.key}');
    if (file.existsSync() && file.lengthSync() > 100000) {
      stdout.writeln('model present: ${file.path}');
      continue;
    }
    if (args.contains('--no-download')) {
      missing++;
      stdout.writeln('model MISSING: ${file.path}\n  get it from ${e.value}');
      continue;
    }
    stdout.write('downloading ${e.key} ... ');
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(Uri.parse(e.value))).close();
      if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode}');
      await response.pipe(file.openWrite());
      stdout.writeln('${(file.lengthSync() / 1e6).toStringAsFixed(1)} MB');
    } catch (err) {
      if (file.existsSync()) file.deleteSync();
      missing++;
      stdout.writeln('failed ($err).\n  Download it by hand from ${e.value}\n  and save it as ${file.path}');
    } finally {
      client.close(force: true);
    }
  }
  stdout.writeln(
    missing == 0
        ? '\nDone. Next: flutter pub get && flutter run --release'
        : '\nProject files are set up, but $missing model file(s) still need to be added to assets/models/ (see above).\n'
            'Then: flutter pub get && flutter run --release',
  );
}
