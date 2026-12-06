#!/usr/bin/env bash
# Builds DPmuscle and installs it on the tablet plugged in by USB (USB debugging on).
# Needs Flutter on this computer. Without it, use the GitHub workflow in .github/workflows instead.
set -e
cd "$(dirname "$0")"

if ! command -v flutter >/dev/null 2>&1; then
  echo "Flutter was not found. Install it from https://docs.flutter.dev/get-started/install,"
  echo "or build in the cloud: see 'Installing without Flutter' in README.md."
  exit 1
fi

echo "[1/4] Generating the Android project files..."
flutter create --org com.tubitak --platforms=android --project-name dpmuscle .

echo "[2/4] Setting up the native layer and downloading the hand-tracking model..."
dart tool/setup_android.dart

echo "[3/4] Checking the engine..."
dart tool/selftest.dart

echo "[4/4] Building and installing..."
flutter pub get
flutter build apk --release
flutter install --release || echo "No tablet found. The APK is at build/app/outputs/flutter-apk/app-release.apk: copy it to the tablet and tap it."
