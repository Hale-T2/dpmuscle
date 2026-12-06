@echo off
rem Builds DPmuscle and installs it on the tablet plugged in by USB (USB debugging on).
rem Needs Flutter on this computer. Without it, use the GitHub workflow in .github\workflows instead.
cd /d "%~dp0"

where flutter >nul 2>nul
if errorlevel 1 (
  echo Flutter was not found. Install it from https://docs.flutter.dev/get-started/install,
  echo or build in the cloud: see "Installing without Flutter" in README.md.
  pause
  exit /b 1
)

echo [1/4] Generating the Android project files...
call flutter create --org com.tubitak --platforms=android --project-name dpmuscle . || goto failed

echo [2/4] Setting up the native layer and downloading the hand-tracking model...
call dart tool\setup_android.dart || goto failed

echo [3/4] Checking the engine...
call dart tool\selftest.dart || goto failed

echo [4/4] Building and installing...
call flutter pub get || goto failed
call flutter build apk --release || goto failed
call flutter install --release
if errorlevel 1 echo No tablet found. The APK is at build\app\outputs\flutter-apk\app-release.apk: copy it to the tablet and tap it.
pause
exit /b 0

:failed
echo.
echo Something went wrong in the step above. Nothing was installed.
pause
exit /b 1
