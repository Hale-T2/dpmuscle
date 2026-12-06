import 'package:flutter/widgets.dart';

/// Colours taken from the instrument: lacquer, key felt, brass, hammer red.
abstract final class Palette {
  static const Color bg = Color(0xFF15181C);
  static const Color surface = Color(0xFF1D2127);
  static const Color stage = Color(0xFF090B0D);
  static const Color ink = Color(0xFFECEEEA);
  static const Color muted = Color(0xFF9BA4AC);
  static const Color line = Color(0xFF30363E);
  static const Color felt = Color(0xFF62BD98);
  static const Color feltSoft = Color(0xFF1F382F);
  static const Color brass = Color(0xFFE3AC4C);
  static const Color brassSoft = Color(0xFF3A2F18);
  static const Color red = Color(0xFFF26D62);
  static const Color redSoft = Color(0xFF40211F);
  static const Color onFelt = Color(0xFF0E1114);
  static const Color scrim = Color(0xD10E1114);

  static Color level(int level) => level >= 2 ? red : (level == 1 ? brass : felt);
}

const TextStyle kBody = TextStyle(fontSize: 14, height: 1.3, color: Palette.ink, decoration: TextDecoration.none);
const TextStyle kMuted = TextStyle(fontSize: 13, height: 1.3, color: Palette.muted);
const TextStyle kTitle = TextStyle(fontSize: 17, height: 1.2, fontWeight: FontWeight.w600, color: Palette.ink);
const List<FontFeature> kTabular = [FontFeature.tabularFigures()];

/// Fixed-point number with a real minus sign, and never a "negative zero".
/// Shown at the end of the status line, so that it is clear which build is on the tablet.
const String kVersion = '1.1';

String fmtNum(double v, [int digits = 0]) {
  final s = v.abs().toStringAsFixed(digits);
  final negative = v < 0 && double.parse(s) != 0;
  return (negative ? '\u2212' : '') + s;
}

String clock(double seconds) {
  final s = seconds.floor();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

enum BtnKind { plain, primary, danger }

class Btn extends StatelessWidget {
  const Btn({super.key, required this.label, required this.onTap, this.kind = BtnKind.plain, this.enabled = true});
  final String label;
  final VoidCallback onTap;
  final BtnKind kind;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final Color fill = switch (kind) {
      BtnKind.primary => Palette.felt,
      BtnKind.danger => Palette.red,
      _ => Palette.surface,
    };
    final Color text = kind == BtnKind.plain ? Palette.ink : Palette.onFelt;
    return Semantics(
      button: true,
      enabled: enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Opacity(
          opacity: enabled ? 1 : 0.4,
          child: Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: kind == BtnKind.plain ? Palette.line : fill),
            ),
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  color: text,
                  fontWeight: kind == BtnKind.plain ? FontWeight.w400 : FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Two-way choice, e.g. camera position.
class Segmented<T> extends StatelessWidget {
  const Segmented({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.enabled = true,
  });
  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Container(
        height: 44,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: Palette.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Palette.line),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final e in options.entries)
              Semantics(
                button: true,
                selected: e.key == value,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: enabled ? () => onChanged(e.key) : null,
                  child: Container(
                    color: e.key == value ? Palette.felt : null,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    alignment: Alignment.center,
                    child: Text(
                      e.value,
                      style: TextStyle(
                        fontSize: 14,
                        color: e.key == value ? Palette.onFelt : Palette.ink,
                        fontWeight: e.key == value ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class Toggle extends StatelessWidget {
  const Toggle({super.key, required this.label, required this.value, required this.onChanged, this.enabled = true});
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      checked: value,
      enabled: enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? () => onChanged(!value) : null,
        child: Opacity(
          opacity: enabled ? 1 : 0.4,
          child: SizedBox(
            height: 44,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 22,
                  height: 22,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: value ? Palette.felt : null,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: value ? Palette.felt : Palette.muted, width: 1.5),
                  ),
                  child: value
                      ? const Text(
                          '✓',
                          style: TextStyle(fontSize: 14, height: 1, color: Palette.onFelt, fontWeight: FontWeight.w700),
                        )
                      : null,
                ),
                const SizedBox(width: 8),
                Text(label, style: kBody),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class Panel extends StatelessWidget {
  const Panel({super.key, required this.child, this.padding = const EdgeInsets.fromLTRB(14, 12, 14, 12)});
  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: Palette.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Palette.line),
      ),
      child: child,
    );
  }
}

/// A rounded box with a coloured bar down its left edge (cues, notices, advice).
class AccentBox extends StatelessWidget {
  const AccentBox({super.key, required this.accent, required this.fill, required this.child, this.radius = 6});
  final Color accent, fill;
  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: ColoredBox(
        color: fill,
        child: Stack(
          children: [
            Padding(padding: const EdgeInsets.fromLTRB(14, 8, 12, 8), child: child),
            Positioned(left: 0, top: 0, bottom: 0, width: 4, child: ColoredBox(color: accent)),
          ],
        ),
      ),
    );
  }
}
