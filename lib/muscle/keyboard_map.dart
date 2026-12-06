import 'dart:math' as math;
import 'dart:typed_data';

/// Where the keys of a piano are, in metres along the keyboard from the left
/// edge of middle C. Pianos share this layout: seven white keys of 23.6 mm to
/// the octave, and the black keys centred on twelve equal divisions of it.
abstract final class Keys {
  static const double whiteWidth = 0.0236;
  static const double octave = 7 * whiteWidth;
  static const List<bool> _black = [false, true, false, true, false, false, true, false, true, false, true, false];
  static const List<int> _whiteIndex = [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6];

  static bool isBlack(int midi) => _black[midi % 12];

  /// Centre of the part of key [midi] that a fingertip plays on.
  static double position(int midi) {
    final oct = (midi ~/ 12) - 5, note = midi % 12;
    final within = _black[note] ? (note + 0.5) * octave / 12 : (_whiteIndex[note] + 0.5) * whiteWidth;
    return oct * octave + within;
  }
}

class _Episode {
  _Episode(this.midi, this.tips, this.known, this.weight) : target = Keys.position(midi);
  final int midi;
  final double target;

  /// Ten fingertips (left thumb..little, right thumb..little) as x, y in the picture; NaN where not seen.
  final Float64List tips;

  /// hand * 5 + finger if the keystroke itself showed who played, else -1.
  final int known;
  final double weight;
}

/// Where each key lies in the camera picture, worked out from the playing itself.
///
/// Every note whose pitch is known was played by one of the fingertips in the
/// picture. There is only one way of laying the keyboard over the picture for
/// which, note after note, some fingertip sits on the key that sounded; this
/// class looks for it. Once it is found, the fingertip over the sounding key
/// is the one that played it, however few frames the tracker delivers.
///
/// The map is a straight keyboard seen in perspective: along the line the
/// hands move on, key position = (p s + q + k r) / (1 + c s), with s measured
/// along the line and r across it.
class KeyboardMap {
  KeyboardMap({int seed = 11}) : _rnd = math.Random(seed);

  static const int capacity = 140;
  static const double inlier = 0.013; // m: a fingertip this close to a key's centre is "on" it
  static const int minInliers = 16;
  static const double minShare = 0.7; // of the remembered notes must have a fingertip on their key
  static const double minSpan = 0.20; // m of keyboard the notes must cover (about an octave and a quarter)

  final math.Random _rnd;
  final List<_Episode> _episodes = [];
  int _sinceFit = 0;

  /// Whether the keyboard has been found in the picture.
  bool known = false;

  /// Typical distance, in metres along the keyboard, between a sounding key and the fingertip found on it.
  double spread = double.infinity;

  /// Notes that fit the map, of [notes] remembered.
  int inliers = 0;
  int get notes => _episodes.length;

  double _ox = 0, _oy = 0, _ax = 1, _ay = 0, _scale = 1;
  double _p = 0, _q = 0, _c = 0, _k = 0;

  void reset() {
    _episodes.clear();
    known = false;
    spread = double.infinity;
    inliers = 0;
    _sinceFit = 0;
  }

  /// Key position (metres along the keyboard) under picture point ([x], [y]); null until [known].
  double? positionAt(double x, double y) => known ? _at(x, y, _p, _q, _c, _k) : null;

  double _s(double x, double y) => ((x - _ox) * _ax + (y - _oy) * _ay) / _scale;
  double _r(double x, double y) => (-(x - _ox) * _ay + (y - _oy) * _ax) / _scale;

  double _at(double x, double y, double p, double q, double c, double k) {
    final s = _s(x, y);
    final den = 1 + c * s;
    if (den < 0.2) return double.nan; // behind the vanishing point: not on the keyboard
    return (p * s + q + k * _r(x, y)) / den;
  }

  /// A note of known pitch and where the fingertips were when it sounded.
  /// [knownFinger] (hand * 5 + finger) when the keystroke itself showed clearly who played it.
  void addNote(int midi, Float64List tips, {int knownFinger = -1}) {
    var seen = 0;
    for (var i = 0; i < 10; i++) {
      if (tips[i * 2].isFinite) seen++;
    }
    if (seen == 0) return;
    _episodes.add(_Episode(midi, Float64List.fromList(tips), knownFinger, knownFinger >= 0 ? 2.0 : 1.0));
    if (_episodes.length > capacity) _episodes.removeAt(0);
    _sinceFit++;
    if (_episodes.length >= minInliers + 4 && _sinceFit >= (known ? 10 : 5)) {
      _sinceFit = 0;
      refit();
    }
  }

  /// The line the hands move along: the main direction of the hands' positions over time.
  bool _findLine() {
    var n = 0;
    var mx = 0.0, my = 0.0;
    final pts = <double>[];
    for (final e in _episodes) {
      for (var hand = 0; hand < 2; hand++) {
        var cx = 0.0, cy = 0.0, c = 0;
        for (var f = 0; f < 5; f++) {
          final i = (hand * 5 + f) * 2;
          if (e.tips[i].isFinite) {
            cx += e.tips[i];
            cy += e.tips[i + 1];
            c++;
          }
        }
        if (c < 3) continue;
        pts
          ..add(cx / c)
          ..add(cy / c);
        mx += cx / c;
        my += cy / c;
        n++;
      }
    }
    if (n < 6) return false;
    mx /= n;
    my /= n;
    var sxx = 0.0, sxy = 0.0, syy = 0.0;
    for (var i = 0; i < pts.length; i += 2) {
      final dx = pts[i] - mx, dy = pts[i + 1] - my;
      sxx += dx * dx;
      sxy += dx * dy;
      syy += dy * dy;
    }
    final angle = 0.5 * math.atan2(2 * sxy, sxx - syy);
    _ax = math.cos(angle);
    _ay = math.sin(angle);
    _ox = mx;
    _oy = my;
    final along = (sxx * _ax * _ax + 2 * sxy * _ax * _ay + syy * _ay * _ay) / n;
    _scale = math.max(math.sqrt(math.max(along, 0)), 1e-3);
    return along > 1e-5;
  }

  /// Sum of the weights of the notes with a fingertip on their key, for one candidate map.
  double _support(double p, double q, double c) {
    var total = 0.0;
    for (final e in _episodes) {
      if (e.known >= 0) {
        final i = e.known * 2;
        if (e.tips[i].isFinite && (_at(e.tips[i], e.tips[i + 1], p, q, c, 0) - e.target).abs() <= inlier) {
          total += e.weight;
        }
        continue;
      }
      for (var f = 0; f < 10; f++) {
        final x = e.tips[f * 2];
        if (!x.isFinite) continue;
        if ((_at(x, e.tips[f * 2 + 1], p, q, c, 0) - e.target).abs() <= inlier) {
          total += e.weight;
          break;
        }
      }
    }
    return total;
  }

  int _pickFinger(_Episode e) {
    if (e.known >= 0 && e.tips[e.known * 2].isFinite) return e.known;
    for (var tries = 0; tries < 20; tries++) {
      final f = _rnd.nextInt(10);
      if (e.tips[f * 2].isFinite) return f;
    }
    return -1;
  }

  /// Looks for the map again from the remembered notes.
  void refit() {
    if (!_findLine()) return;
    final n = _episodes.length;
    var bestP = _p, bestQ = _q, bestC = _c;
    var best = known ? _support(_p, _q, _c) : 0.0;
    var total = 0.0;
    for (final e in _episodes) {
      total += e.weight;
    }
    // Try many small sets of three notes, each with a guess at which fingertip played it,
    // and keep the map that puts a fingertip on the sounding key for the most notes.
    final tries = known && best > 0.7 * total ? 120 : 500;
    for (var it = 0; it < tries; it++) {
      final a = _episodes[_rnd.nextInt(n)], b = _episodes[_rnd.nextInt(n)], d = _episodes[_rnd.nextInt(n)];
      if ((a.target - b.target).abs() < 0.03 ||
          (a.target - d.target).abs() < 0.03 ||
          (b.target - d.target).abs() < 0.03) {
        continue;
      }
      final fa = _pickFinger(a), fb = _pickFinger(b), fd = _pickFinger(d);
      if (fa < 0 || fb < 0 || fd < 0) continue;
      final s1 = _s(a.tips[fa * 2], a.tips[fa * 2 + 1]);
      final s2 = _s(b.tips[fb * 2], b.tips[fb * 2 + 1]);
      final s3 = _s(d.tips[fd * 2], d.tips[fd * 2 + 1]);
      // p s + q - c (X s) = X for the three notes
      final m = [
        [s1, 1.0, -a.target * s1, a.target],
        [s2, 1.0, -b.target * s2, b.target],
        [s3, 1.0, -d.target * s3, d.target],
      ];
      final sol = _solve3(m);
      if (sol == null) continue;
      final p = sol[0], q = sol[1], c = sol[2];
      if (c.abs() > 2.5) continue; // more perspective than any real view of a keyboard
      final support = _support(p, q, c);
      if (support > best) {
        best = support;
        bestP = p;
        bestQ = q;
        bestC = c;
      }
    }
    if (best <= 0) return;
    // Polish: every note takes the fingertip nearest its key, and the map is fitted to those pairs.
    var p = bestP, q = bestQ, c = bestC, k = 0.0;
    var count = 0, lo = double.infinity, hi = -double.infinity, sumSq = 0.0;
    for (var round = 0; round < 4; round++) {
      final ata = Float64List(16), atb = Float64List(4);
      count = 0;
      lo = double.infinity;
      hi = -double.infinity;
      sumSq = 0;
      for (final e in _episodes) {
        var bf = -1;
        var bd = 1.6 * inlier;
        for (var f = 0; f < 10; f++) {
          if (e.known >= 0 && f != e.known) continue;
          final x = e.tips[f * 2];
          if (!x.isFinite) continue;
          final dist = (_at(x, e.tips[f * 2 + 1], p, q, c, k) - e.target).abs();
          if (dist < bd) {
            bd = dist;
            bf = f;
          }
        }
        if (bf < 0) continue;
        if (bd <= inlier) {
          count++;
          sumSq += bd * bd;
          if (e.target < lo) lo = e.target;
          if (e.target > hi) hi = e.target;
        }
        final s = _s(e.tips[bf * 2], e.tips[bf * 2 + 1]), r = _r(e.tips[bf * 2], e.tips[bf * 2 + 1]);
        final w = e.weight / (1 + (bd / inlier) * (bd / inlier));
        final row = [s, 1.0, -e.target * s, r];
        for (var i = 0; i < 4; i++) {
          atb[i] += w * row[i] * e.target;
          for (var j = 0; j < 4; j++) {
            ata[i * 4 + j] += w * row[i] * row[j];
          }
        }
      }
      if (count < 5) break;
      // Keep the across-the-keyboard term small unless the notes really show it.
      ata[15] += 1e-3 * (ata[0] + ata[5]);
      ata[10] += 1e-6 * (ata[0] + ata[5]);
      final sol = _solveSym(ata, atb, 4);
      if (sol == null) break;
      p = sol[0];
      q = sol[1];
      c = sol[2];
      k = sol[3];
    }
    inliers = count;
    // An independent check: where a keystroke itself showed which finger played, that fingertip
    // must sit on the key that sounded.
    var sure = 0, agree = 0;
    for (final e in _episodes) {
      if (e.known < 0 || !e.tips[e.known * 2].isFinite) continue;
      sure++;
      if ((_at(e.tips[e.known * 2], e.tips[e.known * 2 + 1], p, q, c, k) - e.target).abs() <= 1.5 * inlier) agree++;
    }
    final contradicted = sure >= 5 && agree < 0.7 * sure;
    final enough = count >= minInliers && count >= minShare * n && hi - lo >= minSpan && !contradicted;
    if (enough) {
      _p = p;
      _q = q;
      _c = c;
      _k = k;
      spread = math.sqrt(sumSq / count);
      known = true;
    } else if (known && (count < 0.45 * n || contradicted)) {
      // The camera or the piano has moved, or the map was wrong: what was learned no longer fits.
      known = false;
      spread = double.infinity;
    }
  }

  static List<double>? _solve3(List<List<double>> m) {
    for (var col = 0; col < 3; col++) {
      var pivot = col;
      for (var r = col + 1; r < 3; r++) {
        if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
      }
      if (m[pivot][col].abs() < 1e-9) return null;
      final t = m[col];
      m[col] = m[pivot];
      m[pivot] = t;
      for (var r = 0; r < 3; r++) {
        if (r == col) continue;
        final f = m[r][col] / m[col][col];
        for (var cc = col; cc < 4; cc++) {
          m[r][cc] -= f * m[col][cc];
        }
      }
    }
    return [m[0][3] / m[0][0], m[1][3] / m[1][1], m[2][3] / m[2][2]];
  }

  static List<double>? _solveSym(Float64List a, Float64List b, int n) {
    final m = [
      for (var i = 0; i < n; i++) [for (var j = 0; j < n; j++) a[i * n + j], b[i]],
    ];
    for (var col = 0; col < n; col++) {
      var pivot = col;
      for (var r = col + 1; r < n; r++) {
        if (m[r][col].abs() > m[pivot][col].abs()) pivot = r;
      }
      if (m[pivot][col].abs() < 1e-12) return null;
      final t = m[col];
      m[col] = m[pivot];
      m[pivot] = t;
      for (var r = 0; r < n; r++) {
        if (r == col) continue;
        final f = m[r][col] / m[col][col];
        for (var cc = col; cc <= n; cc++) {
          m[r][cc] -= f * m[col][cc];
        }
      }
    }
    return [for (var i = 0; i < n; i++) m[i][n] / m[i][i]];
  }
}
