#!/usr/bin/env bash
# Builds DPmuscle on a Mac and installs it on the iPad plugged in by cable.
# Needs Xcode and Flutter on the Mac. See "Installing on an iPad" in README.md for the steps
# around this script (Apple account, Developer Mode on the iPad, trusting the app).
set -e
cd "$(dirname "$0")"

if [ "$(uname)" != "Darwin" ]; then
  echo "This script is for a Mac: an iPad app can only be built with Xcode."
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "Xcode was not found. Install it from the App Store, open it once, then run this again."
  exit 1
fi
if ! command -v flutter >/dev/null 2>&1; then
  echo "Flutter was not found. Install it from https://docs.flutter.dev/install, then run this again."
  exit 1
fi

echo "[1/5] Generating the iPad project files..."
flutter create --org io.github.halet2 --platforms=ios --project-name dpmuscle .

echo "[2/5] Setting up the iPad project and downloading the hand-tracking model..."
dart tool/setup_ios.dart

echo "[3/5] Checking the engine..."
dart tool/selftest.dart

echo "[4/5] Getting the packages..."
flutter pub get

# An app only opens on an iPad if an Apple account has signed it. Which account is chosen once,
# in Xcode, and is remembered in the ios folder.
if ! grep -q "DEVELOPMENT_TEAM = [A-Za-z0-9]" ios/Runner.xcodeproj/project.pbxproj; then
  echo
  echo "One step is left that only you can do, and only once: tell Xcode who signs the app."
  echo "  1. Xcode is opening the project now."
  echo "  2. In the left column click the blue Runner icon at the very top."
  echo "  3. Under TARGETS choose Runner, then the tab 'Signing & Capabilities'."
  echo "  4. Tick 'Automatically manage signing'. Under Team choose your name."
  echo "     If no name is offered, choose 'Add an Account...' and sign in with your Apple Account."
  echo "  5. Close Xcode and run this script again."
  open ios/Runner.xcworkspace
  exit 0
fi

echo "[5/5] Building and installing on the iPad. The first build takes several minutes:"
echo "      it also downloads Google's hand-tracking library."
flutter build ios --release
if flutter install --release; then
  echo
  echo "Installed. The first time, on the iPad: Settings > General > VPN & Device Management,"
  echo "tap your Apple account under Developer App and trust it. Then open DPmuscle."
  echo "With a free Apple account the app stops opening after 7 days: run this script again."
else
  echo
  echo "The app was built but could not be put on the iPad. Check that the iPad is plugged in and"
  echo "unlocked, that it trusts this Mac, and that Developer Mode is on (Settings > Privacy & Security)."
  exit 1
fi
