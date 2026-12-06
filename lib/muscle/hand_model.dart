import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

/// The MyoSuite hand as a table: skeleton, muscle paths, muscle strength
/// curves and fitted muscle geometry. Built by tool/export/export_myohand.py
/// from the MuJoCo model and checked against it (see tool/selftest.dart).
///
/// The table describes a RIGHT hand with the wrist straight and the palm
/// facing down. A left hand is handled as its mirror image by the caller.
/// Joint angles are radians; lengths metres; forces newtons.

List<double> _nums(Object? v) => [for (final e in v! as List<Object?>) (e! as num).toDouble()];
List<int> _ints(Object? v) => [for (final e in v! as List<Object?>) (e! as num).toInt()];

/// A hinge joint.
class Joint {
  Joint(this.name, this.body, this.pos, this.axis, this.lo, this.hi, this.rest);
  final String name;
  final int body;
  final List<double> pos, axis; // pivot and axis in the body's own frame
  final double lo, hi, rest;
}

class Body {
  Body(this.name, this.parent, this.pos, this.rot, this.mass, this.com, this.joints);
  final String name;
  final int parent; // -1: attached to the fixed upper forearm
  final List<double> pos; // offset in the parent's frame
  final Float64List rot; // 3x3 row-major orientation in the parent's frame
  final double mass;
  final List<double> com;
  final List<int> joints;
}

/// A point of the model: a joint's pivot ([joint] >= 0), a point fixed to a
/// body, or with [body] -1 a point fixed in space.
class Ref {
  const Ref(this.joint, this.body, this.x, this.y, this.z);
  factory Ref.fromJson(Map<String, Object?> m) {
    if (m.containsKey('joint')) return Ref((m['joint']! as num).toInt(), -1, 0, 0, 0);
    final p = _nums(m['pos']);
    return Ref(-1, (m['body']! as num).toInt(), p[0], p[1], p[2]);
  }
  final int joint, body;
  final double x, y, z;
}

class Muscle {
  Muscle({
    required this.name,
    required this.group,
    required this.f0,
    required this.lr0,
    required this.lr1,
    required this.r0,
    required this.r1,
    required this.lmin,
    required this.lmax,
    required this.fpmax,
    required this.path,
    required this.vars,
    required this.terms,
    required this.len,
    required this.momRows,
    required this.momCoef,
  });
  final String name;
  final int group; // index into [HandModel.groups], -1 for none
  final double f0; // peak force, N
  final double lr0, lr1, r0, r1, lmin, lmax, fpmax; // MuJoCo muscle parameters
  final List<Ref> path; // where the muscle runs, for drawing
  final List<int> vars; // joints its geometry depends on
  final List<List<int>> terms; // exponents of each polynomial term, one per variable
  final Float64List len; // polynomial for its length
  final List<int> momRows; // balance equations it acts on
  final List<Float64List> momCoef; // polynomial for its moment arm in each of them
}

/// Positions of every body and joint for one set of joint angles.
class Pose {
  Pose(HandModel m)
      : pos = Float64List(m.bodies.length * 3),
        rot = Float64List(m.bodies.length * 9),
        anchor = Float64List(m.nq * 3),
        axis = Float64List(m.nq * 3);
  final Float64List pos, rot, anchor, axis;
}

/// The muscle problem for one posture: minimise |A u - y|^2 + effort |u|^2
/// with 0 <= u <= upper, where u is each muscle's load.
class MuscleProblem {
  MuscleProblem(this.rows, this.n)
      : a = Float64List(rows * n),
        y = Float64List(rows),
        upper = Float64List(n);
  final int rows, n;
  final Float64List a; // row-major: torque at each balanced joint per unit load of each muscle
  final Float64List y; // torque the muscles must supply at each balanced joint
  final Float64List upper; // share of its peak force each muscle can reach at this length
}

class HandModel {
  HandModel._(
    this.bodies,
    this.joints,
    this.muscles,
    this.landmarks,
    this.tips,
    this.solve,
    this.forearm,
    this.groups,
    this.gravity,
    this.effort,
    this._basePos,
    this._baseRot,
    this.fit,
    this.source,
  ) {
    for (final b in bodies) {
      chain.add([if (b.parent >= 0) ...chain[b.parent], ...b.joints]);
    }
    for (var g = 0; g < groups.length; g++) {
      groupMembers.add([
        for (var i = 0; i < muscles.length; i++)
          if (muscles[i].group == g) i,
      ]);
    }
  }

  factory HandModel.fromJson(String text) {
    final m = jsonDecode(text) as Map<String, Object?>;
    if ((m['format'] as num?)?.toInt() != 1) throw const FormatException('unknown hand model format');
    final joints = [
      for (final j in (m['joints']! as List<Object?>).cast<Map<String, Object?>>())
        Joint(
          j['name']! as String,
          (j['body']! as num).toInt(),
          _nums(j['pos']),
          _nums(j['axis']),
          (j['lo']! as num).toDouble(),
          (j['hi']! as num).toDouble(),
          (j['rest']! as num).toDouble(),
        ),
    ];
    final bodies = [
      for (final b in (m['bodies']! as List<Object?>).cast<Map<String, Object?>>())
        Body(
          b['name']! as String,
          (b['parent']! as num).toInt(),
          _nums(b['pos']),
          _quatToRot(_nums(b['quat'])),
          (b['mass']! as num).toDouble(),
          _nums(b['com']),
          _ints(b['joints']),
        ),
    ];
    final solve = _ints(m['solve']);
    final rowOf = {for (var i = 0; i < solve.length; i++) solve[i]: i};
    final muscles = <Muscle>[];
    for (final u in (m['muscles']! as List<Object?>).cast<Map<String, Object?>>()) {
      final lr = _nums(u['lr']), range = _nums(u['range']);
      final mom = (u['mom']! as Map<String, Object?>);
      muscles.add(
        Muscle(
          name: u['name']! as String,
          group: (u['group']! as num).toInt(),
          f0: (u['f0']! as num).toDouble(),
          lr0: lr[0],
          lr1: lr[1],
          r0: range[0],
          r1: range[1],
          lmin: (u['lmin']! as num).toDouble(),
          lmax: (u['lmax']! as num).toDouble(),
          fpmax: (u['fpmax']! as num).toDouble(),
          path: [
            for (final p in (u['path']! as List<Object?>))
              () {
                final v = _nums(p);
                return Ref(-1, v[0].toInt(), v[1], v[2], v[3]);
              }(),
          ],
          vars: _ints(u['vars']),
          terms: [for (final t in (u['terms']! as List<Object?>)) _ints(t)],
          len: Float64List.fromList(_nums(u['len'])),
          momRows: [for (final k in mom.keys) rowOf[int.parse(k)]!],
          momCoef: [for (final k in mom.keys) Float64List.fromList(_nums(mom[k]))],
        ),
      );
    }
    final base = m['base']! as Map<String, Object?>;
    return HandModel._(
      bodies,
      joints,
      muscles,
      [for (final p in (m['landmarks']! as List<Object?>).cast<Map<String, Object?>>()) Ref.fromJson(p)],
      _ints(m['tips']),
      solve,
      [
        for (final seg in (m['forearm']! as List<Object?>))
          [for (final p in (seg! as List<Object?>).cast<Map<String, Object?>>()) Ref.fromJson(p)],
      ],
      [for (final g in (m['groups']! as List<Object?>)) g! as String],
      (m['gravity']! as num).toDouble(),
      (m['effort']! as num).toDouble(),
      _nums(base['pos']),
      _quatToRot(_nums(base['quat'])),
      {for (final e in (m['fit']! as Map<String, Object?>).entries) e.key: (e.value! as num).toDouble()},
      m['source'] as String? ?? '',
    );
  }

  final List<Body> bodies;
  final List<Joint> joints;
  final List<Muscle> muscles;
  final List<Ref> landmarks; // the 21 hand landmarks in MediaPipe order
  final List<int> tips; // landmark numbers of the five fingertips
  final List<int> solve; // joints whose torque balance the muscles provide
  final List<List<Ref>> forearm; // two line segments standing for radius and ulna
  final List<String> groups;
  final List<List<int>> groupMembers = [];
  final double gravity;
  final double effort;
  final List<double> _basePos;
  final Float64List _baseRot;
  final Map<String, double> fit; // measured accuracy of the fitted muscle geometry
  final String source;

  /// Joints that move each body: its own and those of the bodies it hangs from.
  final List<List<int>> chain = [];

  int get nq => joints.length;

  /// The first three joints are forearm rotation and the two wrist axes; the rest are finger joints.
  static const int wristJoints = 3;

  static Float64List _quatToRot(List<double> q) {
    final w = q[0], x = q[1], y = q[2], z = q[3];
    return Float64List.fromList([
      1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y), //
      2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x), //
      2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y),
    ]);
  }

  Float64List restAngles() => Float64List.fromList([for (final j in joints) j.rest]);

  final Float64List _r = Float64List(9), _t = Float64List(9), _h = Float64List(9);

  /// Works out where every body and joint is for joint angles [q].
  void forward(Float64List q, Pose out) {
    final r = _r, t = _t, h = _h;
    for (var i = 0; i < bodies.length; i++) {
      final b = bodies[i];
      double px, py, pz;
      if (b.parent >= 0) {
        final o = b.parent * 9, po = b.parent * 3;
        for (var k = 0; k < 9; k++) {
          t[k] = out.rot[o + k];
        }
        px = out.pos[po];
        py = out.pos[po + 1];
        pz = out.pos[po + 2];
      } else {
        t.setAll(0, _baseRot);
        px = _basePos[0];
        py = _basePos[1];
        pz = _basePos[2];
      }
      px += t[0] * b.pos[0] + t[1] * b.pos[1] + t[2] * b.pos[2];
      py += t[3] * b.pos[0] + t[4] * b.pos[1] + t[5] * b.pos[2];
      pz += t[6] * b.pos[0] + t[7] * b.pos[1] + t[8] * b.pos[2];
      _mul(t, b.rot, r);
      for (final j in b.joints) {
        final jt = joints[j];
        final jx = jt.pos[0], jy = jt.pos[1], jz = jt.pos[2];
        // The pivot stays where it is while this joint turns.
        final ax = px + r[0] * jx + r[1] * jy + r[2] * jz;
        final ay = py + r[3] * jx + r[4] * jy + r[5] * jz;
        final az = pz + r[6] * jx + r[7] * jy + r[8] * jz;
        final ux = jt.axis[0], uy = jt.axis[1], uz = jt.axis[2];
        out.anchor[j * 3] = ax;
        out.anchor[j * 3 + 1] = ay;
        out.anchor[j * 3 + 2] = az;
        out.axis[j * 3] = r[0] * ux + r[1] * uy + r[2] * uz;
        out.axis[j * 3 + 1] = r[3] * ux + r[4] * uy + r[5] * uz;
        out.axis[j * 3 + 2] = r[6] * ux + r[7] * uy + r[8] * uz;
        final c = math.cos(q[j]), s = math.sin(q[j]), v = 1 - c;
        h[0] = c + ux * ux * v;
        h[1] = ux * uy * v - uz * s;
        h[2] = ux * uz * v + uy * s;
        h[3] = uy * ux * v + uz * s;
        h[4] = c + uy * uy * v;
        h[5] = uy * uz * v - ux * s;
        h[6] = uz * ux * v - uy * s;
        h[7] = uz * uy * v + ux * s;
        h[8] = c + uz * uz * v;
        _mul(r, h, t);
        r.setAll(0, t);
        px = ax - (r[0] * jx + r[1] * jy + r[2] * jz);
        py = ay - (r[3] * jx + r[4] * jy + r[5] * jz);
        pz = az - (r[6] * jx + r[7] * jy + r[8] * jz);
      }
      out.pos[i * 3] = px;
      out.pos[i * 3 + 1] = py;
      out.pos[i * 3 + 2] = pz;
      out.rot.setAll(i * 9, r);
    }
  }

  static void _mul(Float64List a, Float64List b, Float64List out) {
    for (var i = 0; i < 3; i++) {
      for (var j = 0; j < 3; j++) {
        out[i * 3 + j] = a[i * 3] * b[j] + a[i * 3 + 1] * b[3 + j] + a[i * 3 + 2] * b[6 + j];
      }
    }
  }

  /// Writes the position of [ref] into [out] at [o].
  void point(Pose p, Ref ref, Float64List out, int o) {
    if (ref.joint >= 0) {
      out[o] = p.anchor[ref.joint * 3];
      out[o + 1] = p.anchor[ref.joint * 3 + 1];
      out[o + 2] = p.anchor[ref.joint * 3 + 2];
    } else if (ref.body < 0) {
      out[o] = ref.x;
      out[o + 1] = ref.y;
      out[o + 2] = ref.z;
    } else {
      final b = ref.body * 3, r = ref.body * 9;
      out[o] = p.pos[b] + p.rot[r] * ref.x + p.rot[r + 1] * ref.y + p.rot[r + 2] * ref.z;
      out[o + 1] = p.pos[b + 1] + p.rot[r + 3] * ref.x + p.rot[r + 4] * ref.y + p.rot[r + 5] * ref.z;
      out[o + 2] = p.pos[b + 2] + p.rot[r + 6] * ref.x + p.rot[r + 7] * ref.y + p.rot[r + 8] * ref.z;
    }
  }

  /// The body a reference point rides on (-1: fixed in space).
  int bodyOf(Ref ref) => ref.joint >= 0 ? joints[ref.joint].body : ref.body;

  /// The 21 landmarks, 63 numbers.
  void landmarkPoints(Pose p, Float64List out) {
    for (var i = 0; i < landmarks.length; i++) {
      point(p, landmarks[i], out, i * 3);
    }
  }

  /// Torque each joint must supply to hold the hand up against gravity, N m.
  void gravityTorque(Pose p, Float64List tau) {
    tau.fillRange(0, tau.length, 0);
    for (var i = 0; i < bodies.length; i++) {
      final b = bodies[i];
      if (b.mass <= 0) continue;
      final o = i * 3, r = i * 9;
      final cx = p.pos[o] + p.rot[r] * b.com[0] + p.rot[r + 1] * b.com[1] + p.rot[r + 2] * b.com[2];
      final cy = p.pos[o + 1] + p.rot[r + 3] * b.com[0] + p.rot[r + 4] * b.com[1] + p.rot[r + 5] * b.com[2];
      for (final j in chain[i]) {
        // vertical part of (axis x lever arm)
        final k = j * 3;
        tau[j] += b.mass * gravity * (p.axis[k] * (cy - p.anchor[k + 1]) - p.axis[k + 1] * (cx - p.anchor[k]));
      }
    }
  }

  /// How far fingertip [finger] (0 thumb .. 4 little) rises per radian of each
  /// joint: the vertical row of its Jacobian. A key pushing up on the tip with
  /// force F asks each joint for minus this times F.
  void tipLift(Pose p, int finger, Float64List out) {
    out.fillRange(0, out.length, 0);
    final ref = landmarks[tips[finger]];
    final pt = Float64List(3);
    point(p, ref, pt, 0);
    final body = bodyOf(ref);
    if (body < 0) return;
    for (final j in chain[body]) {
      final k = j * 3;
      out[j] = p.axis[k] * (pt[1] - p.anchor[k + 1]) - p.axis[k + 1] * (pt[0] - p.anchor[k]);
    }
  }

  /// Length of every muscle and its moment arm at every balanced joint
  /// ([mom] is muscles x balanced joints, row-major), from the fitted polynomials.
  void muscleGeometry(Float64List q, Float64List length, Float64List mom) {
    final rows = solve.length;
    mom.fillRange(0, mom.length, 0);
    final pw = Float64List(8 * 8);
    for (var i = 0; i < muscles.length; i++) {
      final mu = muscles[i];
      final nv = mu.vars.length;
      for (var v = 0; v < nv; v++) {
        final j = joints[mu.vars[v]];
        final x = (q[mu.vars[v]] - 0.5 * (j.lo + j.hi)) / (0.5 * (j.hi - j.lo));
        var p = 1.0;
        for (var e = 0; e < 8; e++) {
          pw[v * 8 + e] = p;
          p *= x;
        }
      }
      var len = 0.0;
      final nm = mu.momRows.length;
      for (var k = 0; k < mu.terms.length; k++) {
        final t = mu.terms[k];
        var mono = 1.0;
        for (var v = 0; v < nv; v++) {
          mono *= pw[v * 8 + t[v]];
        }
        len += mono * mu.len[k];
        for (var o = 0; o < nm; o++) {
          mom[i * rows + mu.momRows[o]] += mono * mu.momCoef[o][k];
        }
      }
      length[i] = len;
    }
  }

  /// MuJoCo's muscle model at rest: the share of its peak force a muscle can
  /// produce at [length] when fully switched on, and (returned) the force in
  /// newtons it exerts anyway when stretched.
  double muscleStrength(Muscle mu, double length, Float64List reachOut, int i) {
    final l0 = (mu.lr1 - mu.lr0) / math.max(1e-15, mu.r1 - mu.r0);
    final l = mu.r0 + (length - mu.lr0) / math.max(1e-15, l0);
    final a = 0.5 * (mu.lmin + 1), b = 0.5 * (1 + mu.lmax);
    double fl;
    if (l < mu.lmin || l > mu.lmax) {
      fl = 0;
    } else if (l <= a) {
      final x = (l - mu.lmin) / math.max(1e-15, a - mu.lmin);
      fl = 0.5 * x * x;
    } else if (l <= 1) {
      final x = (1 - l) / math.max(1e-15, 1 - a);
      fl = 1 - 0.5 * x * x;
    } else if (l <= b) {
      final x = (l - 1) / math.max(1e-15, b - 1);
      fl = 1 - 0.5 * x * x;
    } else {
      final x = (mu.lmax - l) / math.max(1e-15, mu.lmax - b);
      fl = 0.5 * x * x;
    }
    reachOut[i] = fl;
    if (l <= 1) return 0;
    if (l <= b) {
      final x = (l - 1) / math.max(1e-15, b - 1);
      return mu.f0 * mu.fpmax * 0.5 * x * x;
    }
    return mu.f0 * mu.fpmax * (0.5 + (l - b) / math.max(1e-15, b - 1));
  }

  /// Sets up the muscle problem for joint angles [q] and five upward fingertip
  /// forces in newtons ([tipForces], thumb to little finger).
  ///
  /// [passiveLimit]: the most a stretched muscle's elastic pull may count for, as a share of
  /// its peak force. The generic hand is very stiff at the ends of its range (a lumbrical
  /// pulls with two thirds of its peak force when a finger is clawed), which no real hand
  /// confirms and which a slightly wrong finger posture is enough to trigger.
  MuscleProblem problem(
    Float64List q,
    Float64List tipForces, {
    Pose? pose,
    MuscleProblem? into,
    double passiveLimit = double.infinity,
  }) {
    final p = pose ?? Pose(this);
    forward(q, p);
    final rows = solve.length, n = muscles.length;
    final out = into ?? MuscleProblem(rows, n);
    final need = Float64List(nq), lift = Float64List(nq);
    gravityTorque(p, need);
    for (var k = 0; k < 5; k++) {
      if (tipForces[k] <= 0) continue;
      tipLift(p, k, lift);
      for (var j = 0; j < nq; j++) {
        need[j] -= lift[j] * tipForces[k];
      }
    }
    final length = Float64List(n), mom = Float64List(n * rows), passive = Float64List(n);
    muscleGeometry(q, length, mom);
    for (var i = 0; i < n; i++) {
      passive[i] = math.min(muscleStrength(muscles[i], length[i], out.upper, i), passiveLimit * muscles[i].f0);
    }
    for (var r = 0; r < rows; r++) {
      var y = need[solve[r]];
      for (var i = 0; i < n; i++) {
        final arm = mom[i * rows + r];
        // A pulling muscle shortens: its torque is -(moment arm) x (pull).
        out.a[r * n + i] = -arm * muscles[i].f0;
        y += arm * passive[i];
      }
      out.y[r] = y;
    }
    return out;
  }
}
