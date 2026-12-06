import 'dart:math' as math;
import 'dart:typed_data';

/// One Euro filter bank for 21 landmarks x 3 axes: steady when the hand is
/// still, low lag when it moves fast. Same form and numbers as dptutor's live
/// filter.
class PointFilter {
  PointFilter({this.minCutoff = 3.0, this.beta = 40.0, this.dCutoff = 1.0});
  final double minCutoff, beta, dCutoff;
  final Float64List _x = Float64List(63);
  final Float64List _dx = Float64List(63);
  double _t = 0;
  bool _init = false;

  static double _alpha(double cutoff, double dt) {
    final tau = 1 / (2 * math.pi * cutoff);
    return 1 / (1 + tau / dt);
  }

  void reset() => _init = false;

  /// Filters [input] (63 values) sampled at time [t] seconds into [out].
  void apply(Float64List input, double t, Float64List out) {
    if (!_init || t - _t > 0.5) {
      _x.setAll(0, input);
      _dx.fillRange(0, 63, 0);
      _t = t;
      _init = true;
      out.setAll(0, input);
      return;
    }
    final dt = math.max(t - _t, 1e-3);
    _t = t;
    final ad = _alpha(dCutoff, dt);
    for (var i = 0; i < 63; i++) {
      final dx = (input[i] - _x[i]) / dt;
      _dx[i] += ad * (dx - _dx[i]);
      _x[i] += _alpha(minCutoff + beta * _dx[i].abs(), dt) * (input[i] - _x[i]);
      out[i] = _x[i];
    }
  }
}
