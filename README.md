# DPmuscle — Galaxy Tab S9 FE

A live picture of the muscle load of piano playing, worked out on the tablet.

The camera watches the hands, a MIDI piano or the microphone supplies the notes,
and the screen shows both forearms and hands as a 3D line figure whose muscles
change colour with the load each note asks of them, with bars for six muscle
groups per hand.

![The screen with the made-up player](docs/preview_above.png)

*Drawn by `tool/preview.dart` from the app's own figure code and the made-up
player. It is not a photograph of a tablet.*

It is a demonstration, not a measuring instrument. Read "What the picture
means" before showing it to anyone.

Video and sound are analysed in memory and never stored or sent; the Android app
has no INTERNET permission. On an iPad that promise takes a different form: see
"Privacy on the iPad".

## Where this stands

**Version 1.0 ran on a Galaxy Tab S9 FE on 6 December 2026**, at an upright
piano, with the microphone. What that first run showed:

- It installs and starts. The camera, the tracking of both hands (labelled
  left and right correctly), the hearing of notes and the picture all work.
- **Not one of 190 notes was matched to a finger.** Hand tracking delivered 7 to
  12 results a second (the camera 30) while the screen was being recorded, and
  the matching step needed about 20. So the colours came from hand posture
  alone; the key forces never reached the muscles.
- With the microphone not calibrated, forces read up to 58 N.
- A clawed finger posture alone lit an arm up at 40 to 50%.

**Version 1.1 answers those four points, so far only in simulation:**

- Notes are matched by the shape of a keystroke in the fingertip positions,
  which works from about 6 results a second upward, and by the fingertip's
  place over the sounding key once the program has found the keys in the
  picture (see "In simulation" for how well).
- An uncalibrated microphone takes its loudness scale from the playing, and no
  force can read above 30 N.
- The elastic pull of a stretched muscle counts for at most 5% of its peak
  force, and a tracked shape no hand can take is ignored.
- The status line shows the tracker's time per frame and how notes were
  matched, and ends with the version.

**Version 1.2 (this one) adds an iPad version, which has not been built by
Xcode or run on an iPad yet.** The Dart program is the same on both tablets.
The iPad's camera, hand-tracking, microphone and MIDI layer is new Swift code
(`native/ios/dpmuscle_ios`), the counterpart of `MainActivity.kt`. See
"Installing on an iPad".

Checked on a computer:

- The iPad's Swift code was type-checked on Linux with the Swift 5.10 compiler
  against Apple's iOS 16.5 SDK, the iOS headers of Flutter 3.50.2, and the
  public interface of Google's MediaPipe 1.3.0 copied from its source. Swift's
  package tool resolved MediaPipe 1.3.0 for it. `tool/setup_ios.dart` was run
  on the iPad project files that Flutter 3.50.2 generates.
- `dart tool/selftest.dart`: 73 checks, all passing. They compare the tablet's
  arithmetic with numbers computed by MuJoCo from the MyoSuite model, and run a
  made-up player and piano through the whole chain, also with the tracker as
  slow as on the tablet.
- The Dart code was analysed against the Flutter 3.50.2 framework sources with
  no errors (one small Flutter dependency, `package:listen`, was replaced by a
  stand-in because it could not be downloaded).
- The cloud build of version 1.0 produced a working APK.

**Not checked:**

- The iPad version has not been compiled by Xcode, linked with the real
  hand-tracking library or run. What only an iPad can show: that the picture
  is the right way up for both cameras and both ways of holding the iPad, the
  frame rates the camera really gives, whether the graphics chip runs the
  model, the timing of sound against the picture, MIDI.
- No result of version 1.1 on the Android tablet is recorded here yet. Whether
  notes now reach the right fingers at a real piano is the open question: it
  depends on how steady the tracked fingertips are on real hands, which the
  simulation can only assume (0.8 mm and 2 mm of jitter).
- Whether the notes heard through the microphone are the notes played. The
  pitches shown in the first run looked believable; nobody has compared them
  with the score.
- MIDI input, loudness calibration, an external microphone.
- Whether the tablet tracks faster on the processor than on the graphics chip,
  or without screen recording. Try both settings (Settings, "Hand tracking on")
  and read the number in the status line.
- Heat and battery over a long session.

## Installing on the Android tablet

**With Flutter on your computer.** Plug in the tablet (USB debugging on) and run
`install_windows.bat` (double-click) or `./install_mac_linux.sh`. Or by hand:

```bash
unzip dpmuscle.zip && cd dpmuscle
flutter create --org com.tubitak --platforms=android --project-name dpmuscle .
dart tool/setup_android.dart      # patches Gradle + manifest, installs MainActivity.kt, downloads the hand-tracking model
dart tool/selftest.dart           # 73 checks
flutter pub get
flutter run --release
```

**Without Flutter.** Put the contents of the `dpmuscle` folder in a GitHub
repository. The workflow in `.github/workflows/build_apk.yml` runs the same
steps in the cloud. Open the Actions tab, wait for the run to finish and open
it; under Artifacts, `DPmuscle.apk` is the app itself and `DPmuscle-APK` the
same file zipped. GitHub only lets signed-in users download them. On the
tablet, tap the downloaded APK in My Files and allow the installation.

Every cloud build is signed with a new throwaway key, so Android will not
install one build over another: uninstall the old DPmuscle first.

The setup script edits the files `flutter create` generates instead of replacing
them. If the model download fails it prints the address; save the file into
`assets/models/`.

## Installing on an iPad

Not tried on an iPad yet (see "Where this stands"). An iPad only opens an app
that an Apple account has signed, and the signing is done by Xcode on a Mac.
A free Apple account is enough; with it the app stops opening after 7 days and
is installed again the same way.

**What the Mac needs.** The current Xcode, which itself needs a recent macOS: an
iPad Pro (M5) wants Xcode 26 or later, and Xcode 26 wants macOS Sequoia 15.6 or
later. And Flutter 3.50 or later (https://docs.flutter.dev/install). Xcode is a
large download; allow an hour for the first setup.

**Once, on the Mac.**

1. Install Xcode from the App Store and open it once. Then, in Terminal:

   ```bash
   sudo sh -c 'xcode-select -s /Applications/Xcode.app/Contents/Developer && xcodebuild -runFirstLaunch'
   sudo xcodebuild -license
   xcodebuild -downloadPlatform iOS
   ```

2. Install Flutter and check it with `flutter doctor`. CocoaPods, which the
   check may ask for, is not needed for DPmuscle.
3. Get the project: `git clone https://github.com/Hale-T2/dpmuscle.git`, then
   `cd dpmuscle`.

**Once, on the iPad.** Plug it into the Mac and tap **Trust**. Then
**Settings → Privacy & Security → Developer Mode**: switch it on, restart, and
confirm. The switch only appears after the iPad has met a Mac with Xcode.

**Installing, and installing again after 7 days.** With the iPad plugged in and
unlocked:

```bash
bash install_ipad.sh
```

The first time, the script stops and opens Xcode so that you can choose who
signs the app: the blue **Runner** icon at the top of the left column → target
**Runner** → **Signing & Capabilities** → tick **Automatically manage signing**
→ **Team**: your name (or **Add an Account…** and sign in with your Apple
account). Close Xcode and run the script again. The first build takes several
minutes and downloads Google's hand-tracking library.

When the app is on the iPad, the first time: **Settings → General → VPN &
Device Management**, tap your Apple account under Developer App and trust it.

The same steps by hand:

```bash
flutter create --org io.github.halet2 --platforms=ios --project-name dpmuscle .
dart tool/setup_ios.dart          # permission texts, landscape only, downloads the hand-tracking model
dart tool/selftest.dart           # 73 checks
flutter pub get
flutter run --release             # needs the signing team chosen in Xcode, as above
```

**Without a Mac at hand.** `.github/workflows/build_ios.yml` compiles the iPad
app on one of GitHub's Macs at every push, without signing it. That shows
whether the code builds; what it makes cannot be installed. The end of its
output is kept in the branch `build-logs` (file `ios.txt`).

### Privacy on the iPad

DPmuscle's own code keeps video and sound in memory, writes nothing to disk and
opens no network connection, on the iPad as on Android. Two things differ:

- iPadOS has no permission that forbids an app the network, so the iPad version
  cannot carry the same guarantee in its settings as the Android one.
- The hand tracker is Google's MediaPipe library, release 1.3.0. Its own privacy
  file declares that it collects performance data and other diagnostic data for
  analytics, not linked to a person and not used for tracking. It declares
  nothing about pictures or sound. What the library actually sends has not been
  examined here.

To be sure that nothing leaves the iPad, use it in Airplane Mode: DPmuscle needs
no network. (Trusting the app the first time does need the internet, once.)

The first time you look for MIDI pianos, iPadOS may ask whether DPmuscle may use
Bluetooth, because some MIDI devices are Bluetooth ones. A piano on a USB cable
does not need it.

### Differences from the Android version

- The camera always delivers a 16:9 picture near 1280×720. "Fastest" stops at
  120 frames a second.
- The front camera's Center Stage (the picture following the player) is
  switched off while DPmuscle runs: the keys have to stay where they are.
- An iPad is expected to deliver sound in buffers of about a tenth of a second,
  so a note is heard a little later than on Android. Its time stamp is still
  the time it was captured.
- The microphone runs in iPadOS's measurement mode, which leaves out automatic
  gain control. Where the iPad offers several built-in microphones, each is
  listed separately.
- Hand tracking uses MediaPipe 1.3.0 (Android: 0.10.14) with the same model
  file. Results should agree closely; that has not been compared.
- Hand tracking starts on the processor, not the graphics chip. Try **Settings →
  Hand tracking on → Graphics chip** and **Frames a second → 60**, and keep
  whichever the status line shows to be faster.

## Using it

**First, without a piano.** Tap **Demo**. A made-up player plays through all ten
fingers, soft to loud. If the arms and bars move, the app itself works.

**MIDI piano (the exact way).**

1. Join the piano's **USB TO HOST** socket (the square one) to the tablet's
   USB-C port.
2. On the piano, leave **touch sensitivity on Medium**.
3. **Settings → Notes come from → MIDI piano.** The app connects to the first
   piano it finds; tap **Look for pianos** if you plugged it in afterwards.
4. Play. No calibration. The microphone is switched off, and you can turn the
   piano's own sound down.

**Acoustic piano (microphone).**

1. Stand the tablet 0.5 to 1 m from the piano and leave it there.
2. **Settings → Calibrate**: one note as softly as you can, four times; then as
   loudly as is comfortable, four times. Until then forces are only a rough
   guide.
3. Play. An external microphone, the sampling rate and the gain can be chosen in
   Settings. A chord is heard as one sound and shared equally between the
   fingers that came down together.

**The picture.**

- **From above / Palm side** turns the arms over: extensors run along the back
  of the forearm and hand, flexors along the palm side.
- **Scale** sets the load shown as full red: 8, 15, 30 or 60% of a muscle's peak
  force. Playing uses little of a muscle's strength, so 15% is the default.
- A dot on a fingertip marks a key being pressed, coloured by its force.
- **Swap left and right** (Settings) if the hands are labelled the wrong way
  round.

**Where to put the tablet.** To the side of or in front of the keyboard, looking
down at an angle, so that the camera sees the fingers bend. Straight overhead is
the worst view. Both hands should fill a good part of the picture, in plenty of
steady light. Keep the tablet still: it works out where the keys are from the
playing, and has to start again if it is moved.

**The status line** (bottom of the screen) tells you how far to trust the
picture:

- *tracking N a second, M ms a frame*: how often the hands are located. At 20
  or more, most notes reach the right finger; under 10, many do not. Try
  **Settings → Hand tracking on → Processor** and keep whichever is faster.
  Recording the screen slows it down.
- *notes to a finger: N (K by place), unmatched M*: a note that is not matched
  colours nothing. If the first number stays at 0, the picture shows posture
  only.
- *keys found*: after about twenty single notes spread over more than an
  octave, the program knows which key lies where in the picture, and uses the
  fingertip over the sounding key to name the finger ("by place").

## What the picture means

The model is the MyoSuite hand (23 joints and 39 muscles per hand). Thirty times
a second the app:

1. turns the model's fingers until its bones point the way the tracked ones do;
2. gives each note to the finger that went down as it sounded (and, once the
   keys have been found in the picture, that sits over the sounding key), and
   takes the force the note needed at that fingertip (from MIDI velocity or
   loudness, with dptutor's force model);
3. asks which muscle loads balance gravity and those key forces with the least
   total effort, and colours each muscle by its load.

A muscle's **load** is the force it produces as a share of the most force it
can ever produce.

So the colours show **which muscles the posture and the key force require**.
They do not show what a particular player's muscles are doing:

- **Tension is invisible.** Pulling with opposing muscles at once, or pressing
  harder than the note needs, costs real effort that this estimate cannot see.
  A tense player and a relaxed one playing the same notes look the same.
- **The answer is one of many.** 39 muscles move 23 joints, so many patterns
  fit. The least-effort one is a convention. In this model it gives much of the
  knuckle work to the small muscles inside the hand.
- **Generic hand.** An average adult hand, not the player's. The left hand is
  the mirror image of the right.
- **The wrist is not tracked.** It is drawn straight with the palm level. Load
  from a bent wrist is not shown.
- **Sideways knuckle torque is ignored** (left to the joint's ligaments).
- **Forces are estimates**, good to about a factor of two once the microphone
  is calibrated (or with MIDI). Before calibration the loudest tenth of the
  notes played so far is simply taken to be forte: the numbers are then of the
  right order, but a quiet piece and a loud one look alike.
- **Stretched muscles are played down.** The generic hand is very stiff at the
  ends of its range: a clawed finger alone asked for 40% load. The elastic pull
  of a stretched muscle is therefore counted only up to 5% of its peak force.
  This departs from the MyoSuite model on purpose.
- **Not every note finds its finger**, and some go to a neighbouring finger.
  The status line counts them.
- **Timing.** A note is coloured when it has been matched to a finger: about
  0.1 s after it sounds with fast tracking, up to 0.4 s with slow tracking. It
  then fades.

Use it to show which muscle groups a movement loads and how load grows with
loudness. Do not quote its percentages as measurements.

## How the tablet does it without MuJoCo

MyoSuite's model runs in the MuJoCo simulator, which is not available on
Android or iPadOS. `tool/export/export_myohand.py` turns the model into a table
(`assets/muscle/myohand.json`, 146 kB) on a computer, and the tablet does the
arithmetic itself in Dart:

| Part | How | Agreement with MuJoCo |
|---|---|---|
| Skeleton, landmarks, gravity | reproduced exactly | 0.0000004 mm |
| Muscle strength curves | MuJoCo's formula, reproduced exactly | 0.00000001 N |
| Muscle lengths and moment arms | polynomials fitted to 40,000 sampled finger positions | moment arms 0.03 mm typical, 2.7 mm at worst (one thumb extensor), on 8,000 positions not used for fitting |
| Least-effort solver | exact, written for this problem | optimality conditions hold to 15 decimal places |

The effect of the one approximation on what the screen shows: 95% of muscle
loads are within about 0.1% of peak force of MuJoCo's own answer, and the worst
found was 6%; the group bars differ by under 4% at worst.

One deliberate difference: in the MuJoCo model the tendon of one small muscle
(the first interosseous, on the index finger) snaps across a wrapping surface
when the index knuckle is nearly straight, and the muscle turns from a flexor
into an extensor. That is an artefact of the model's geometry. The table keeps
the muscle on the palm side throughout. In about one sampled position in eight
MuJoCo is on the other side of that jump, and there the loads of the index
finger's muscles differ from MuJoCo's by 1% on average and up to 31%.

## In simulation

The made-up player is the hand model driving its own fingers. Its landmarks are
handed to the program as a tracker would report them, with random jitter added.

**Even timing** (84 notes, both hands, single notes and chords, every frame
delivered at once):

| Notes from | Tracking jitter | Frames a second | Notes on the right finger |
|---|---|---|---|
| MIDI | none | 60 | 84 of 84 |
| MIDI | 0.8 mm | 30, 60 or 120 | 84 of 84 |
| MIDI | 2 mm | 60 | 83 of 84 |
| microphone | 0.8 mm | 60 | 84 of 84, no phantom second fingers |

Through the microphone path the force was typically 4% under the true value,
with a range of 0.55 to 1.47 times.

**As on the tablet.** The camera delivers 30 frames a second, the tracker
skips the frames that arrive while it is busy, results and sound arrive late,
and the player's hands move over a real keyboard layout seen by a camera at
the bass end or on the music stand. Each figure comes from about 1,200 notes of
a passage at five notes a second; the ranges cover MIDI and microphone and the
two camera positions.

| Tracking results a second | Jitter | Right finger: keystroke only | Right finger: with the keys' places |
|---|---|---|---|
| 28 | 0.8 mm | 91 to 94% | 92 to 99% |
| 28 | 2 mm | 73 to 75% | 85 to 93% |
| 16 | 0.8 mm | 90 to 93% | 92 to 98% |
| 16 | 2 mm | 47 to 50% | 65 to 78% |
| 8.6 | 0.8 mm | 87 to 89% | 91 to 97% |
| 8.6 | 2 mm | 28 to 29% | 48 to 68% |

In the last row 9 to 17% of the notes went to a wrong finger, most of them to
the finger next to the right one, and the rest were left unmatched. Version 1.0
gave 0% at 8.6 results a second, which is what the tablet showed.

**At the speed an iPad should reach** (same passages, camera and tracker at 60
a second, run on 8 December 2026):

| Tracking results a second | Jitter | Right finger: keystroke only | Right finger: with the keys' places |
|---|---|---|---|
| 60 | 0.8 mm | 91 to 94% | 91 to 99% |
| 60 | 2 mm | 89 to 91% | 91 to 98% |

At 100 results a second from a 120-a-second camera the figures are within two
points of these.

Three things follow. Tracking speed matters most when tracking is noisy, and
little when it is clean. The jitter of real tracked hands, which nobody has
measured yet for this program, decides which row applies. And the simulation
gives every frame its own independent error, which flatters fast tracking:
real jitter is partly shared between neighbouring frames.

## Files

| File | Holds |
|---|---|
| `lib/muscle/hand_model.dart` | the table: skeleton, muscle geometry and strength, the muscle problem |
| `lib/muscle/box_solver.dart` | the exact least-effort solver |
| `lib/muscle/hand_fit.dart` | palm frame, left or right, fitting the model's fingers |
| `lib/muscle/note_tracker.dart` | which finger played each note; force on each fingertip |
| `lib/muscle/keyboard_map.dart` | where the keys are in the camera picture, learned from the notes played |
| `lib/muscle/muscle_engine.dart` | the whole chain for both hands |
| `lib/muscle/arm_figure.dart` | the picture of the arms, as lines |
| `lib/muscle/synthetic_player.dart` | the made-up player |
| `lib/audio/` | note starts, loudness, pitch and the force model (from dptutor) |
| `lib/ui/` | the screen |
| `lib/services/pose_service.dart`, `native/android/MainActivity.kt` | camera, hand tracking, microphone, MIDI on Android (from dptutor) |
| `native/ios/dpmuscle_ios/` | the same for the iPad, in Swift, as a small Flutter plugin |
| `assets/muscle/myohand.json` | the exported model |
| `test_data/reference.json` | MuJoCo's numbers for the self-test |
| `tool/selftest.dart` | the 73 checks |
| `tool/preview.dart` | draws the screen as an SVG file without a tablet |
| `tool/export/` | the exporter (Python, MuJoCo, myo-sim) and its reference code |
| `tool/setup_android.dart` | one-time Android setup |
| `tool/setup_ios.dart`, `install_ipad.sh` | one-time iPad setup; build and install from a Mac |
| `.github/workflows/` | cloud builds: the Android APK, and a compile check of the iPad app |

To rebuild the table after changing the exporter:
`pip install mujoco==3.17.0 myo-sim==0.2.5 numpy`, then
`python tool/export/export_myohand.py`, then `dart tool/selftest.dart`.

## Related

- **dptutor**: posture and key-force coaching on the same tablet. DPmuscle
  reuses its camera, sound, MIDI and force code and adds the muscle model.
- **DPmuscle PC**: the same estimate on Windows, with MuJoCo drawing the full
  bone-and-muscle model. It is the reference this table is checked against.
- **DPMyotutor** (planned): the full version for the iPad. The iPad layer of
  DPmuscle is its starting point.

The MyoSuite models are © their authors, Apache 2.0 licence:
https://github.com/MyoHub/myosuite
