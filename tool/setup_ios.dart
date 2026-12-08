// One-time iPad setup. Run from the project root on a Mac, after `flutter create`:
//
//   dart tool/setup_ios.dart            (add --no-download to skip the model file)
//
// The iPad's native layer needs no installing: it is the small plugin in native/ios/dpmuscle_ios,
// which pubspec.yaml points to and Flutter builds as a Swift package. What is left for this
// script is the part `flutter create` generates afresh on every computer:
//   1. ios/Runner/Info.plist: why the app asks for the camera, the microphone and Bluetooth
//      (without these texts iPadOS closes the app at the first request), the name under the
//      icon, landscape only
//   2. ios/Runner.xcodeproj: iOS 15 as the oldest system, which the hand tracker needs
//   3. downloads the hand-tracking model into assets/models/
// It is safe to run more than once.
import 'dart:io';

const String marker = 'dpmuscle setup';
const String minimumIos = '15.0';
const String createCommand = 'flutter create --org io.github.halet2 --platforms=ios --project-name dpmuscle .';
const Map<String, String> models = {
  'hand_landmarker.task':
      'https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task',
};

/// Shown by iPadOS when it asks for the camera, the microphone or Bluetooth. An app that asks
/// without having its text here is closed on the spot.
const Map<String, String> reasons = {
  'NSCameraUsageDescription':
      'DPmuscle watches your hands at the keyboard. The picture is analysed on this iPad and is not saved.',
  'NSMicrophoneUsageDescription':
      'DPmuscle listens for the notes you play. The sound is analysed on this iPad and is not saved.',
  // iPadOS may ask this when an app first looks for MIDI devices, since some are Bluetooth ones.
  'NSBluetoothAlwaysUsageDescription': 'DPmuscle can take the notes from a MIDI piano connected by Bluetooth.',
};

const List<String> landscape = ['UIInterfaceOrientationLandscapeLeft', 'UIInterfaceOrientationLandscapeRight'];

Never fail(String message) {
  stderr.writeln('setup_ios: $message');
  exit(1);
}

String _xml(String text) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// Sets [key] to [value] (a ready-made plist element) in the top-level dictionary of [plist]:
/// replaces the element that follows the key if the key is there, adds both at the end if not.
String setPlistValue(String plist, String key, String value) {
  final existing = RegExp(
    '(<key>${RegExp.escape(key)}</key>\\s*)(<string>[^<]*</string>|<true/>|<false/>|<array>[\\s\\S]*?</array>|<array/>)',
  ).firstMatch(plist);
  if (existing != null) {
    return plist.replaceRange(existing.start, existing.end, '${existing.group(1)}$value');
  }
  final end = plist.lastIndexOf('</dict>');
  if (end < 0) fail('Info.plist has no closing </dict>.');
  return plist.replaceRange(end, end, '\t<key>$key</key>\n\t$value\n');
}

String patchInfoPlist(String plist) {
  for (final e in reasons.entries) {
    plist = setPlistValue(plist, e.key, '<string>${_xml(e.value)}</string>');
  }
  plist = setPlistValue(plist, 'CFBundleDisplayName', '<string>DPmuscle</string>');
  // The screen is laid out for a tablet lying on its side, and the camera looks along the keys.
  final sides = '<array>\n${[for (final o in landscape) '\t\t<string>$o</string>\n'].join()}\t</array>';
  plist = setPlistValue(plist, 'UISupportedInterfaceOrientations', sides);
  plist = setPlistValue(plist, 'UISupportedInterfaceOrientations~ipad', sides);
  plist = setPlistValue(plist, 'UIRequiresFullScreen', '<true/>');
  if (!plist.contains(marker)) {
    final dict = plist.indexOf('<dict>');
    if (dict < 0) fail('Info.plist has no <dict>.');
    plist = plist.replaceRange(
      dict,
      dict,
      '<!-- $marker: camera, microphone and Bluetooth texts, landscape only. '
      'The app itself opens no network connection. -->\n',
    );
  }
  return plist;
}

/// Raises every IPHONEOS_DEPLOYMENT_TARGET below [minimumIos] to it. Returns the text unchanged
/// if all are high enough already.
String patchDeploymentTarget(String project) {
  final wanted = double.parse(minimumIos);
  return project.replaceAllMapped(RegExp(r'IPHONEOS_DEPLOYMENT_TARGET = ([0-9.]+);'), (m) {
    final parts = m.group(1)!.split('.');
    final have = double.tryParse(parts.take(2).join('.')) ?? 0;
    return have >= wanted ? m.group(0)! : 'IPHONEOS_DEPLOYMENT_TARGET = $minimumIos;';
  });
}

Future<void> main(List<String> args) async {
  final info = File('ios/Runner/Info.plist');
  final project = File('ios/Runner.xcodeproj/project.pbxproj');
  if (!info.existsSync() || !project.existsSync()) {
    fail('the ios folder was not found. Run this from the project root after\n  $createCommand');
  }
  if (!File('native/ios/dpmuscle_ios/ios/dpmuscle_ios/Package.swift').existsSync()) {
    fail('native/ios/dpmuscle_ios is missing: the iPad\'s native layer is not in this folder.');
  }
  if (!File('pubspec.yaml').readAsStringSync().contains('dpmuscle_ios')) {
    fail('pubspec.yaml does not list dpmuscle_ios, so Flutter would build the app without its native layer.');
  }

  // Info.plist
  final before = info.readAsStringSync();
  final after = patchInfoPlist(before);
  if (after != before) info.writeAsStringSync(after);
  stdout.writeln('${after != before ? 'patched ' : 'already set up: '}${info.path}');

  // Oldest iOS
  final p = project.readAsStringSync();
  final q = patchDeploymentTarget(p);
  if (q != p) project.writeAsStringSync(q);
  stdout.writeln('${q != p ? 'raised the oldest iOS to $minimumIos in ' : 'oldest iOS is fine in '}${project.path}');
  if (!q.contains('FlutterGeneratedPluginSwiftPackage')) {
    stdout.writeln(
      '  note: this project is not yet set up for Swift packages. Flutter 3.50 or newer does that by\n'
      '  itself. If the build says a plugin is "only compatible with Swift Package Manager", run\n'
      '    flutter config --enable-swift-package-manager\n'
      '  or update Flutter, then build again.',
    );
  }

  // Model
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
        ? '\nDone. Next: flutter pub get, then flutter run --release with the iPad plugged in.'
        : '\nProject files are set up, but $missing model file(s) still need to be added to assets/models/ (see above).',
  );
}
