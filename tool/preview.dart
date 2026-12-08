// Draws what the app's screen shows for the made-up player, as an SVG file,
// without a tablet. The arms come from the same code the app draws them with
// (lib/muscle/arm_figure.dart); the rest of the screen is laid out here to
// match lib/ui/muscle_screen.dart. Run from the project root:
//
//   dart tool/preview.dart                 writes preview.svg at a moment when a loud note is struck
//   dart tool/preview.dart 12.4 below out.svg    time in seconds, view (above/below), file name
import 'dart:io';
import 'dart:math' as math;

import '../lib/audio/force_model.dart';
import '../lib/muscle/arm_figure.dart';
import '../lib/muscle/hand_fit.dart';
import '../lib/muscle/hand_model.dart';
import '../lib/muscle/muscle_engine.dart';
import '../lib/muscle/synthetic_player.dart';

const double fullScale = 0.15;
const String bg = '#15181C', surface = '#1D2127', stage = '#090B0D', ink = '#ECEEEA', muted = '#9BA4AC';
const String line = '#30363E', felt = '#62BD98', brass = '#E3AC4C';

String _rgb(int argb) => '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
String _alpha(int argb) => (((argb >> 24) & 0xFF) / 255).toStringAsFixed(3);
String _n(double v) => v.toStringAsFixed(1);
String _esc(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;');

void main(List<String> args) {
  final model = HandModel.fromJson(File('assets/muscle/myohand.json').readAsStringSync());
  final score = demoScore(length: 60);
  final player = SyntheticPlayer(model, score);
  final engine = MuscleEngine(model, ForceModel.midi())..cameraPicture = false; // as in the app's Demo
  // Default moment: shortly after the loudest chord of the first minute has been matched.
  var at = args.isNotEmpty ? double.parse(args[0]) : 0.0;
  if (at <= 0) {
    final loud = score.where((n) => n.velocity >= 115).toList();
    at = loud[loud.length ~/ 2].t + 0.22;
  }
  final fromBelow = args.length > 1 && args[1] == 'below';
  final file = args.length > 2 ? args[2] : 'preview.svg';

  var prev = 0.0, lastNote = '';
  for (var n = 0; n / 60 <= at; n++) {
    final t = n / 60;
    engine.addFrame(t, [player.observe(1, t), player.observe(0, t)]);
    player.onsetsBetween(prev, t).forEach(engine.addNote);
    for (final r in player.releasesBetween(prev, t)) {
      engine.noteOff(r.$1, r.$2);
    }
    for (final e in engine.matchNotes(t)) {
      lastNote = e.label;
    }
    if (n.isEven) engine.solve(t, 1 / 30);
    prev = t;
  }

  const w = 1536.0, h = 960.0;
  final s = StringBuffer()
    ..writeln('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 $w $h" width="$w" height="$h" '
        'font-family="Roboto, Helvetica, Arial, sans-serif">')
    ..writeln('<rect width="$w" height="$h" fill="$bg"/>');
  void text(String t, double x, double y,
          {double size = 13, String fill = muted, String anchor = 'start', int weight = 400}) =>
      s.writeln('<text x="${_n(x)}" y="${_n(y)}" font-size="$size" fill="$fill" text-anchor="$anchor" '
          'font-weight="$weight">${_esc(t)}</text>');

  // Top bar
  text('DPmuscle', 12, 42, size: 22, fill: ink, weight: 700);
  text('estimated muscle load while you play', 124, 40, size: 14, fill: brass);
  if (lastNote.isNotEmpty) text('last note:  $lastNote', 400, 40, size: 14, fill: ink);
  for (final b in const [('Use the camera', 1318.0, 112.0, true), ('Settings', 1438.0, 86.0, false)]) {
    s.writeln(
        '<rect x="${b.$2}" y="11" width="${b.$3}" height="44" rx="8" fill="${b.$4 ? felt : surface}" stroke="${b.$4 ? felt : line}"/>');
    text(b.$1, b.$2 + b.$3 / 2, 38, size: 14, fill: b.$4 ? '#0E1114' : ink, anchor: 'middle', weight: b.$4 ? 600 : 400);
  }

  // Middle row: the camera stage (made-up player) and the arms.
  const top = 66.0, rowH = 668.0, leftW = 714.3, rightX = 12 + leftW + 12, rightW = 785.7;
  final stageH = leftW * 9 / 16, stageY = top + (rowH - stageH) / 2;
  s.writeln('<rect x="12" y="${_n(stageY)}" width="${_n(leftW)}" height="${_n(stageH)}" rx="10" fill="$stage"/>');
  text('Made-up player (no camera)', 24, stageY + 26);
  for (var side = 0; side < 2; side++) {
    final img = engine.hands[side].image;
    if (img == null) continue;
    final color = side == 0 ? felt : brass;
    String pt(int i) => '${_n(12 + img[i * 3] * leftW)},${_n(stageY + img[i * 3 + 1] * stageH)}';
    for (final b in kSkeleton) {
      s.writeln(
          '<polyline points="${pt(b[0])} ${pt(b[1])}" stroke="$color" stroke-width="3" stroke-linecap="round" fill="none"/>');
    }
    for (var i = 0; i < 21; i++) {
      final p = pt(i).split(',');
      s.writeln('<circle cx="${p[0]}" cy="${p[1]}" r="2.2" fill="#fff"/>');
    }
    text(side == 0 ? 'left' : 'right', 12 + img[0] * leftW, stageY + img[1] * stageH + 22,
        size: 14, fill: color, anchor: 'middle', weight: 600);
  }
  s.writeln('<rect x="${_n(rightX)}" y="$top" width="${_n(rightW)}" height="$rowH" rx="10" fill="$stage"/>');
  final frame = ArmFigure(model).build(engine, rightW - 16, rowH - 88, fromBelow: fromBelow, fullScale: fullScale);
  s.writeln('<clipPath id="arms"><rect width="${_n(rightW - 16)}" height="${rowH - 88}"/></clipPath>'
      '<g transform="translate(${_n(rightX + 8)} ${top + 34})" clip-path="url(#arms)" fill="none" '
      'stroke-linecap="round" stroke-linejoin="round">');
  for (final st in frame.strokes) {
    final pts = [for (var i = 0; i < st.points.length; i += 2) '${_n(st.points[i])},${_n(st.points[i + 1])}'].join(' ');
    s.writeln(
        '<polyline points="$pts" stroke="${_rgb(st.argb)}" stroke-opacity="${_alpha(st.argb)}" stroke-width="${st.width.toStringAsFixed(2)}"/>');
  }
  for (final d in frame.dots) {
    s.writeln(
        '<circle cx="${_n(d.x)}" cy="${_n(d.y)}" r="${_n(d.radius)}" fill="${_rgb(d.argb)}" fill-opacity="${_alpha(d.argb)}" stroke="none"/>');
  }
  s.writeln('</g>');
  text(fromBelow ? 'palm side: the flexors' : 'back of the hand: the extensors', rightX + 12, top + 24);
  final keyX = rightX + rightW - 330;
  text('rest', keyX - 6, top + 24, anchor: 'end');
  for (var i = 0; i < 55; i++) {
    s.writeln(
        '<rect x="${_n(keyX + i * 2)}" y="${top + 15}" width="2.4" height="9" fill="${_rgb(heatArgb(i / 54))}"/>');
  }
  text('${(fullScale * 100).round()}% of the muscle’s peak force', keyX + 118, top + 24);
  text('LEFT', rightX + 12, top + rowH - 20);
  text('RIGHT', rightX + rightW - 12, top + rowH - 20, anchor: 'end');

  // Bars
  const barsY = 744.0, barsH = 196.0, panelW = 750.0;
  for (var side = 0; side < 2; side++) {
    final x0 = 12 + side * (panelW + 12);
    s.writeln('<rect x="$x0" y="$barsY" width="$panelW" height="$barsH" rx="10" fill="$surface" stroke="$line"/>');
    final x = x0 + 14, y = barsY + 12, innerW = panelW - 28, innerH = barsH - 24;
    final hand = engine.hands[side];
    final total = hand.forces.reduce((a, b) => a + b);
    text(side == 0 ? 'LEFT HAND' : 'RIGHT HAND', x, y + 14, size: 15, fill: ink, weight: 600);
    if (total > 0.05) text('key force ${total.toStringAsFixed(1)} N', x + innerW, y + 14, anchor: 'end');
    final levels = engine.groupLevels(side);
    const rowsTop = 26.0, labelW = 150.0, numW = 44.0;
    final rowHeight = (innerH - 22 - rowsTop) / levels.length;
    final barLeft = labelW + 8, barW = innerW - barLeft - numW - 6, barH = math.min(16.0, rowHeight - 6);
    for (var g = 0; g < levels.length; g++) {
      final by = y + rowsTop + g * rowHeight + (rowHeight - barH) / 2;
      text(model.groups[g], x, by + barH - 3);
      s.writeln(
          '<rect x="${_n(x + barLeft)}" y="${_n(by)}" width="${_n(barW)}" height="${_n(barH)}" rx="${_n(barH / 2)}" fill="$line"/>');
      final frac = (levels[g] / fullScale).clamp(0.0, 1.0);
      if (frac > 0.004) {
        s.writeln(
            '<rect x="${_n(x + barLeft)}" y="${_n(by)}" width="${_n(math.max(barH, barW * frac))}" height="${_n(barH)}" '
            'rx="${_n(barH / 2)}" fill="${_rgb(heatArgb(loadLevel(levels[g], fullScale)))}"/>');
      }
      text('${(levels[g] * 100).round()}%', x + innerW, by + barH - 3, size: 14, fill: ink, anchor: 'end');
    }
    final busiest = [
      for (final m in engine.strongest(side, 3))
        if (m.$2 > 0.02) '${muscleLabel(m.$1)} ${(m.$2 * 100).round()}%',
    ];
    text(busiest.isEmpty ? 'at rest' : 'busiest: ${busiest.join(',  ')}', x, y + innerH - 4, size: 12);
  }
  text(
      'made-up player  ·  notes to a finger: ${engine.notes.matched}, unmatched ${engine.notes.unmatched}  ·  version 1.2',
      12,
      956,
      size: 12);
  s.writeln('</svg>');
  File(file).writeAsStringSync(s.toString());
  stdout.writeln(
      'Wrote $file (time ${at.toStringAsFixed(2)} s, ${fromBelow ? 'palm side' : 'from above'}; last note: $lastNote)');
}
