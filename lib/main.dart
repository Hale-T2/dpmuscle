import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'ui/muscle_screen.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Landscape suits a tablet standing beside the keyboard or on the music desk.
  await SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  runApp(const DpMuscleApp());
}

/// Built on the widgets layer only (no Material, no plugins), so the project
/// has a single dependency: the Flutter SDK itself.
class DpMuscleApp extends StatelessWidget {
  const DpMuscleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return WidgetsApp(
      title: 'DPmuscle',
      color: Palette.bg,
      textStyle: kBody,
      debugShowCheckedModeBanner: false,
      builder: (context, _) => const ColoredBox(
        color: Palette.bg,
        child: SafeArea(child: MuscleScreen()),
      ),
    );
  }
}
