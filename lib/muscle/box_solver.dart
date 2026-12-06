import 'dart:math' as math;
import 'dart:typed_data';

/// Solves the symmetric positive-definite system H x = b in place ([h] is
/// n x n row-major and is overwritten; the answer replaces [b]). Returns false
/// if H is not positive definite.
bool choleskySolve(Float64List h, Float64List b, int n) {
  for (var j = 0; j < n; j++) {
    var d = h[j * n + j];
    for (var k = 0; k < j; k++) {
      d -= h[j * n + k] * h[j * n + k];
    }
    if (d <= 0) return false;
    d = math.sqrt(d);
    h[j * n + j] = d;
    for (var i = j + 1; i < n; i++) {
      var s = h[i * n + j];
      for (var k = 0; k < j; k++) {
        s -= h[i * n + k] * h[j * n + k];
      }
      h[i * n + j] = s / d;
    }
  }
  for (var i = 0; i < n; i++) {
    var s = b[i];
    for (var k = 0; k < i; k++) {
      s -= h[i * n + k] * b[k];
    }
    b[i] = s / h[i * n + i];
  }
  for (var i = n - 1; i >= 0; i--) {
    var s = b[i];
    for (var k = i + 1; k < n; k++) {
      s -= h[k * n + i] * b[k];
    }
    b[i] = s / h[i * n + i];
  }
  return true;
}

/// Minimises |A u - y|^2 + effort |u|^2 subject to 0 <= u <= upper, exactly.
///
/// [a] is rows x n, row-major. An active-set method: each variable either sits
/// on a bound or is free; the free ones are solved for exactly; a free variable
/// that would leave its range is stopped at the bound; a bound variable is
/// released when that lowers the cost. With 39 muscles this takes well under a
/// millisecond. [violation], if given, receives the largest remaining breach of
/// the optimality conditions (0 means exactly optimal).
Float64List solveBox(
  Float64List a,
  int rows,
  int n,
  Float64List y,
  Float64List upper,
  double effort, {
  List<double>? violation,
}) {
  final h = Float64List(n * n), c = Float64List(n);
  for (var i = 0; i < n; i++) {
    for (var j = i; j < n; j++) {
      var s = 0.0;
      for (var r = 0; r < rows; r++) {
        s += a[r * n + i] * a[r * n + j];
      }
      h[i * n + j] = s;
      h[j * n + i] = s;
    }
    h[i * n + i] += effort;
    var s = 0.0;
    for (var r = 0; r < rows; r++) {
      s += a[r * n + i] * y[r];
    }
    c[i] = s;
  }
  var scale = 1.0;
  for (var i = 0; i < n; i++) {
    scale = math.max(scale, c[i].abs());
  }
  final tol = 1e-11 * scale;
  final u = Float64List(n);
  final state = Int8List(n)..fillRange(0, n, -1); // -1 at zero, +1 at its upper bound, 0 free
  final free = <int>[];
  final hf = Float64List(n * n), z = Float64List(n), g = Float64List(n);

  void gradient() {
    for (var i = 0; i < n; i++) {
      var s = -c[i];
      for (var j = 0; j < n; j++) {
        s += h[i * n + j] * u[j];
      }
      g[i] = s;
    }
  }

  for (var outer = 0; outer < 40 * n; outer++) {
    gradient();
    var best = -1;
    var gain = tol;
    for (var i = 0; i < n; i++) {
      if (upper[i] <= 1e-12 || state[i] == 0) continue; // a muscle with no reach stays at zero
      final v = state[i] < 0 ? -g[i] : g[i];
      if (v > gain) {
        gain = v;
        best = i;
      }
    }
    if (best < 0) break;
    state[best] = 0;
    for (var inner = 0; inner < 4 * n; inner++) {
      free.clear();
      for (var i = 0; i < n; i++) {
        if (state[i] == 0) free.add(i);
      }
      final nf = free.length;
      if (nf == 0) break;
      for (var p = 0; p < nf; p++) {
        final i = free[p];
        var s = c[i];
        for (var j = 0; j < n; j++) {
          if (state[j] != 0) s -= h[i * n + j] * u[j];
        }
        z[p] = s;
        for (var q = 0; q < nf; q++) {
          hf[p * nf + q] = h[i * n + free[q]];
        }
      }
      if (!choleskySolve(hf, z, nf)) break;
      var alpha = 1.0;
      var outside = false;
      for (var p = 0; p < nf; p++) {
        final i = free[p];
        if (z[p] < -1e-13) {
          outside = true;
          alpha = math.min(alpha, (0 - u[i]) / (z[p] - u[i]));
        } else if (z[p] > upper[i] + 1e-13) {
          outside = true;
          alpha = math.min(alpha, (upper[i] - u[i]) / (z[p] - u[i]));
        }
      }
      if (!outside) {
        for (var p = 0; p < nf; p++) {
          final i = free[p];
          u[i] = z[p] < 0 ? 0 : (z[p] > upper[i] ? upper[i] : z[p]);
        }
        break;
      }
      alpha = math.max(0, alpha);
      for (var p = 0; p < nf; p++) {
        final i = free[p];
        final old = u[i], target = z[p];
        final step = target < -1e-13
            ? (0 - old) / (target - old)
            : (target > upper[i] + 1e-13 ? (upper[i] - old) / (target - old) : double.infinity);
        if (step <= alpha + 1e-12) {
          // this one reaches its bound first (or together with the first): stop it there
          u[i] = target < 0 ? 0 : upper[i];
          state[i] = target < 0 ? -1 : 1;
        } else {
          u[i] = old + alpha * (target - old);
        }
      }
    }
  }
  if (violation != null) {
    gradient();
    var worst = 0.0;
    for (var i = 0; i < n; i++) {
      if (upper[i] <= 1e-12) continue;
      final v = u[i] <= 1e-12 ? math.max(-g[i], 0.0) : (u[i] >= upper[i] - 1e-12 ? math.max(g[i], 0.0) : g[i].abs());
      worst = math.max(worst, v);
    }
    violation
      ..clear()
      ..add(worst / scale);
  }
  return u;
}
