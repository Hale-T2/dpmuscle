import 'dart:math' as math;
import 'dart:typed_data';

import 'box_solver.dart';
import 'hand_model.dart';

/// Geometry of one tracked hand: 21 landmarks in the MediaPipe layout, as 63
/// numbers. Landmark 0 is the wrist; 1-4 the thumb (base, knuckle, last joint,
/// tip); 5-8 index, 9-12 middle, 13-16 ring, 17-20 little finger.
const List<int> kTips = [4, 8, 12, 16, 20];
const List<int> kKnuckles = [2, 5, 9, 13, 17];
const List<String> kFingerNames = ['thumb', 'index', 'middle', 'ring', 'little'];

/// The 15 finger bones matched between the tracked hand and the model: (from, to).
const List<List<int>> kBones = [
  [1, 2], [2, 3], [3, 4], //
  [5, 6], [6, 7], [7, 8], //
  [9, 10], [10, 11], [11, 12], //
  [13, 14], [14, 15], [15, 16], //
  [17, 18], [18, 19], [19, 20],
];

/// Lines drawn between landmarks for the on-screen skeleton.
const List<List<int>> kSkeleton = [
  [0, 1], [1, 2], [2, 3], [3, 4], //
  [0, 5], [5, 6], [6, 7], [7, 8], //
  [5, 9], [9, 10], [10, 11], [11, 12], //
  [9, 13], [13, 14], [14, 15], [15, 16], //
  [13, 17], [17, 18], [18, 19], [19, 20], [0, 17],
];

/// The palm's own axes as the rows of a rotation ([rot], 9 numbers): across
/// the knuckles, along the middle metacarpal, and through the palm.
///
/// The same construction is applied to the tracked hand and to the model
/// hand, so coordinates in this frame can be compared directly.
void palmFrame(Float64List p, Float64List rot) {
  final ox = p[0], oy = p[1], oz = p[2];
  var mx = p[27] - ox, my = p[28] - oy, mz = p[29] - oz; // wrist to middle knuckle
  final ml = math.max(math.sqrt(mx * mx + my * my + mz * mz), 1e-12);
  mx /= ml;
  my /= ml;
  mz /= ml;
  final ax = p[15] - ox, ay = p[16] - oy, az = p[17] - oz; // wrist to index knuckle
  final bx = p[51] - ox, by = p[52] - oy, bz = p[53] - oz; // wrist to little-finger knuckle
  var nx = ay * bz - az * by, ny = az * bx - ax * bz, nz = ax * by - ay * bx;
  final nl = math.max(math.sqrt(nx * nx + ny * ny + nz * nz), 1e-12);
  nx /= nl;
  ny /= nl;
  nz /= nl;
  var cx = my * nz - mz * ny, cy = mz * nx - mx * nz, cz = mx * ny - my * nx; // across
  final cl = math.max(math.sqrt(cx * cx + cy * cy + cz * cz), 1e-12);
  cx /= cl;
  cy /= cl;
  cz /= cl;
  rot[0] = cx;
  rot[1] = cy;
  rot[2] = cz;
  rot[3] = mx;
  rot[4] = my;
  rot[5] = mz;
  rot[6] = cy * mz - cz * my; // through the palm
  rot[7] = cz * mx - cx * mz;
  rot[8] = cx * my - cy * mx;
}

/// Landmarks relative to the wrist, in the palm's own axes.
void toPalm(Float64List p, Float64List out, [Float64List? rotation]) {
  final r = rotation ?? Float64List(9);
  if (rotation == null) palmFrame(p, r);
  final ox = p[0], oy = p[1], oz = p[2];
  for (var i = 0; i < 21; i++) {
    final x = p[i * 3] - ox, y = p[i * 3 + 1] - oy, z = p[i * 3 + 2] - oz;
    out[i * 3] = r[0] * x + r[1] * y + r[2] * z;
    out[i * 3 + 1] = r[3] * x + r[4] * y + r[5] * z;
    out[i * 3 + 2] = r[6] * x + r[7] * y + r[8] * z;
  }
}

/// How far the fingertips sit to one side of the palm plane, in palm lengths.
/// Its SIGN tells a left hand from a right one, because fingers only curl
/// toward the palm; near zero (a flat hand) it says nothing.
double curlIndicator(Float64List palm) {
  final len = math.max(math.sqrt(palm[27] * palm[27] + palm[28] * palm[28] + palm[29] * palm[29]), 1e-6);
  var s = 0.0;
  for (var f = 1; f < 5; f++) {
    s += palm[kTips[f] * 3 + 2] - palm[kKnuckles[f] * 3 + 2];
  }
  return s / 4 / len;
}

/// Turns the model's fingers until its bones point the way the tracked ones do.
class HandFitter {
  HandFitter(this.model)
      : q = model.restAngles(),
        _pose = Pose(model),
        _lo = Float64List.fromList([for (final j in model.joints) j.lo]),
        _hi = Float64List.fromList([for (final j in model.joints) j.hi]),
        _rest = model.restAngles() {
    model.forward(q, _pose);
    model.landmarkPoints(_pose, _world);
    palmFrame(_world, palmRot);
    toPalm(_world, _local, palmRot);
    curlSign = curlIndicator(_local) >= 0 ? 1 : -1;
  }

  final HandModel model;

  /// All 23 joint angles. The first three (forearm and wrist) stay at their rest values.
  final Float64List q;

  /// The model palm's axes. They never move, because the wrist is held still.
  final Float64List palmRot = Float64List(9);

  /// Which way along the palm's third axis the model's fingers curl (+1 or -1).
  late final double curlSign;

  final Pose _pose;
  final Float64List _lo, _hi, _rest;
  final Float64List _world = Float64List(63), _local = Float64List(63);
  static const int _nf = 20, _w = HandModel.wristJoints;
  final Float64List _pj = Float64List(21 * 3 * _nf); // how each landmark moves per radian of each finger joint
  final Float64List _jac = Float64List(45 * _nf), _res = Float64List(45);
  final Float64List _h = Float64List(_nf * _nf), _g = Float64List(_nf);

  /// The model hand's own landmarks in its palm frame for the current angles.
  Float64List palmLandmarks([Float64List? angles]) {
    model.forward(angles ?? q, _pose);
    model.landmarkPoints(_pose, _world);
    final out = Float64List(63);
    toPalm(_world, out, palmRot);
    return out;
  }

  /// Left or right, read from the shape itself. Returns +1 for a right hand,
  /// -1 for a left hand, 0 when the hand is too flat to tell.
  int chirality(Float64List palm) {
    final c = curlIndicator(palm);
    if (c.abs() < 0.08) return 0;
    return (c > 0) == (curlSign > 0) ? 1 : -1;
  }

  /// Lets an untracked hand drift back to its resting shape.
  void relax([double rate = 0.1]) {
    for (var j = _w; j < q.length; j++) {
      q[j] += rate * (_rest[j] - q[j]);
    }
  }

  /// How far the model's bones were from the tracked ones at the last [fit]: the typical
  /// difference in direction, in radians. Small numbers are tracking noise; a large one means
  /// the tracker reported a shape no hand can take.
  double lastError = 0;

  /// Matches the model to tracked landmarks given in the palm frame ([palm],
  /// 63 numbers, a right hand). Starts from the previous answer, so a few
  /// steps per frame are enough. Bone DIRECTIONS are matched, not positions,
  /// so a hand larger or smaller than the model's does not bias the angles.
  void fit(Float64List palm, {int iterations = 3}) {
    final r = palmRot;
    for (var it = 0; it < iterations; it++) {
      model.forward(q, _pose);
      model.landmarkPoints(_pose, _world);
      toPalm(_world, _local, r);
      _pj.fillRange(0, _pj.length, 0);
      for (var i = 1; i < 21; i++) {
        final body = model.bodyOf(model.landmarks[i]);
        final px = _world[i * 3], py = _world[i * 3 + 1], pz = _world[i * 3 + 2];
        for (final j in model.chain[body]) {
          if (j < _w) continue;
          final k = j * 3;
          final dx = px - _pose.anchor[k], dy = py - _pose.anchor[k + 1], dz = pz - _pose.anchor[k + 2];
          final ax = _pose.axis[k], ay = _pose.axis[k + 1], az = _pose.axis[k + 2];
          final vx = ay * dz - az * dy, vy = az * dx - ax * dz, vz = ax * dy - ay * dx;
          final o = (i * 3) * _nf + (j - _w);
          _pj[o] = r[0] * vx + r[1] * vy + r[2] * vz;
          _pj[o + _nf] = r[3] * vx + r[4] * vy + r[5] * vz;
          _pj[o + 2 * _nf] = r[6] * vx + r[7] * vy + r[8] * vz;
        }
      }
      for (var b = 0; b < kBones.length; b++) {
        final from = kBones[b][0], to = kBones[b][1];
        // model bone
        var ux = _local[to * 3] - _local[from * 3];
        var uy = _local[to * 3 + 1] - _local[from * 3 + 1];
        var uz = _local[to * 3 + 2] - _local[from * 3 + 2];
        final len = math.max(math.sqrt(ux * ux + uy * uy + uz * uz), 1e-6);
        ux /= len;
        uy /= len;
        uz /= len;
        // tracked bone
        var tx = palm[to * 3] - palm[from * 3];
        var ty = palm[to * 3 + 1] - palm[from * 3 + 1];
        var tz = palm[to * 3 + 2] - palm[from * 3 + 2];
        final tl = math.max(math.sqrt(tx * tx + ty * ty + tz * tz), 1e-9);
        tx /= tl;
        ty /= tl;
        tz /= tl;
        _res[b * 3] = ux - tx;
        _res[b * 3 + 1] = uy - ty;
        _res[b * 3 + 2] = uz - tz;
        if (b == 0) lastError = 0;
        lastError +=
            (_res[b * 3] * _res[b * 3] + _res[b * 3 + 1] * _res[b * 3 + 1] + _res[b * 3 + 2] * _res[b * 3 + 2]) / 15;
        if (b == kBones.length - 1) lastError = math.sqrt(lastError);
        for (var c = 0; c < _nf; c++) {
          final dx = _pj[(to * 3) * _nf + c] - _pj[(from * 3) * _nf + c];
          final dy = _pj[(to * 3 + 1) * _nf + c] - _pj[(from * 3 + 1) * _nf + c];
          final dz = _pj[(to * 3 + 2) * _nf + c] - _pj[(from * 3 + 2) * _nf + c];
          final along = ux * dx + uy * dy + uz * dz; // only turning changes a direction
          _jac[(b * 3) * _nf + c] = (dx - ux * along) / len;
          _jac[(b * 3 + 1) * _nf + c] = (dy - uy * along) / len;
          _jac[(b * 3 + 2) * _nf + c] = (dz - uz * along) / len;
        }
      }
      for (var i = 0; i < _nf; i++) {
        for (var j = i; j < _nf; j++) {
          var s = 0.0;
          for (var k = 0; k < 45; k++) {
            s += _jac[k * _nf + i] * _jac[k * _nf + j];
          }
          _h[i * _nf + j] = s;
          _h[j * _nf + i] = s;
        }
        _h[i * _nf + i] += 2e-3;
        var s = 1e-3 * (q[i + _w] - _rest[i + _w]);
        for (var k = 0; k < 45; k++) {
          s += _jac[k * _nf + i] * _res[k];
        }
        _g[i] = s;
      }
      if (!choleskySolve(_h, _g, _nf)) return;
      for (var i = 0; i < _nf; i++) {
        final j = i + _w;
        final v = q[j] - _g[i];
        q[j] = v < _lo[j] ? _lo[j] : (v > _hi[j] ? _hi[j] : v);
      }
    }
  }
}
