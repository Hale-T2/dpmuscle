"""The hand model's arithmetic written out plainly in NumPy, exactly as the
tablet does it in Dart (lib/muscle/hand_model.dart). export_myohand.py checks
every function here against MuJoCo before anything is exported, so the Dart
code can be checked against numbers produced by this file.
"""
from __future__ import annotations

import numpy as np


def quat_mul(a, b):
    w1, x1, y1, z1 = a
    w2, x2, y2, z2 = b
    return np.array([w1 * w2 - x1 * x2 - y1 * y2 - z1 * z2, w1 * x2 + x1 * w2 + y1 * z2 - z1 * y2,
                     w1 * y2 - x1 * z2 + y1 * w2 + z1 * x2, w1 * z2 + x1 * y2 - y1 * x2 + z1 * w2])


def quat_rot(q, v):
    w, x, y, z = q
    r = np.array([[1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
                  [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
                  [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)]])
    return r @ np.asarray(v)


def axis_angle(axis, angle):
    s = np.sin(angle / 2)
    return np.array([np.cos(angle / 2), axis[0] * s, axis[1] * s, axis[2] * s])


class Skeleton:
    """Bodies in parent-before-child order, hinge joints, points fixed to bodies."""

    def __init__(self, model: dict):
        self.m = model
        self.bodies = model["bodies"]
        self.joints = model["joints"]
        self.nq = len(self.joints)
        # joints that move each body (its own and its ancestors')
        self.chain = []
        for b in self.bodies:
            up = list(self.chain[b["parent"]]) if b["parent"] >= 0 else []
            self.chain.append(up + list(b["joints"]))

    def forward(self, q):
        """Body positions and orientations, joint pivots and axes, all in model space."""
        m = self.m
        nb = len(self.bodies)
        pos = np.zeros((nb, 3))
        quat = np.zeros((nb, 4))
        anchor = np.zeros((self.nq, 3))
        axis = np.zeros((self.nq, 3))
        for i, b in enumerate(self.bodies):
            if b["parent"] >= 0:
                pp, pq = pos[b["parent"]], quat[b["parent"]]
            else:
                pp, pq = np.array(m["base"]["pos"]), np.array(m["base"]["quat"])
            p = pp + quat_rot(pq, b["pos"])
            qt = quat_mul(pq, b["quat"])
            for j in b["joints"]:
                jt = self.joints[j]
                a = p + quat_rot(qt, jt["pos"])  # the pivot, fixed while this joint turns
                ax = quat_rot(qt, jt["axis"])
                qt = quat_mul(qt, axis_angle(jt["axis"], q[j]))
                p = a - quat_rot(qt, jt["pos"])
                anchor[j], axis[j] = a, ax
            pos[i], quat[i] = p, qt / np.linalg.norm(qt)
        return pos, quat, anchor, axis

    def point(self, fk, ref):
        """A reference point: {'joint': j} is that joint's pivot, {'body': b, 'pos': p} a point
        fixed to a body, body -1 meaning fixed in space."""
        pos, quat, anchor, _ = fk
        if "joint" in ref:
            return anchor[ref["joint"]]
        if ref["body"] < 0:
            return np.array(ref["pos"])
        return pos[ref["body"]] + quat_rot(quat[ref["body"]], ref["pos"])

    def point_body(self, ref):
        return self.joints[ref["joint"]]["body"] if "joint" in ref else ref["body"]

    def jacobian(self, fk, p, body):
        """How a point fixed to `body` moves per radian of each joint, shape (3, nq)."""
        _, _, anchor, axis = fk
        J = np.zeros((3, self.nq))
        if body >= 0:
            for j in self.chain[body]:
                J[:, j] = np.cross(axis[j], p - anchor[j])
        return J

    def gravity(self, fk):
        """Torque each joint must supply to hold the limb up against gravity."""
        pos, quat, anchor, axis = fk
        g = self.m["gravity"]
        tau = np.zeros(self.nq)
        for i, b in enumerate(self.bodies):
            if b["mass"] <= 0:
                continue
            com = pos[i] + quat_rot(quat[i], b["com"])
            for j in self.chain[i]:
                tau[j] += b["mass"] * g * np.cross(axis[j], com - anchor[j])[2]
        return tau


def muscle_strength(mu: dict, length: float):
    """(active, passive): the pull in newtons a muscle adds when fully switched
    on, and the pull it exerts anyway when stretched, at a given length.
    MuJoCo's muscle model at zero velocity."""
    lo, hi = mu["lr"]
    r0, r1 = mu["range"]
    l0 = (hi - lo) / max(1e-15, r1 - r0)
    L = r0 + (length - lo) / max(1e-15, l0)
    lmin, lmax = mu["lmin"], mu["lmax"]
    a, b = 0.5 * (lmin + 1), 0.5 * (1 + lmax)
    if L < lmin or L > lmax:
        fl = 0.0
    elif L <= a:
        x = (L - lmin) / max(1e-15, a - lmin)
        fl = 0.5 * x * x
    elif L <= 1:
        x = (1 - L) / max(1e-15, 1 - a)
        fl = 1 - 0.5 * x * x
    elif L <= b:
        x = (L - 1) / max(1e-15, b - 1)
        fl = 1 - 0.5 * x * x
    else:
        x = (lmax - L) / max(1e-15, lmax - b)
        fl = 0.5 * x * x
    if L <= 1:
        fp = 0.0
    elif L <= b:
        x = (L - 1) / max(1e-15, b - 1)
        fp = mu["fpmax"] * 0.5 * x * x
    else:
        x = (L - b) / max(1e-15, b - 1)
        fp = mu["fpmax"] * (0.5 + x)
    return mu["f0"] * fl, mu["f0"] * fp


def monomials(x, terms):
    """Value of each product of powers, e.g. term (2, 0, 1) is x0^2 * x2."""
    out = np.ones(len(terms))
    for k, t in enumerate(terms):
        for v, e in zip(x, t):
            if e:
                out[k] *= v ** e
    return out


def all_terms(nvars: int, degree: int):
    """Every exponent tuple with total degree <= `degree`, in a fixed order."""
    out = []

    def rec(prefix, left):
        if len(prefix) == nvars:
            out.append(tuple(prefix))
            return
        for e in range(left + 1):
            rec(prefix + [e], left - e)

    rec([], degree)
    return out


class Surrogate:
    """Muscle lengths and moment arms as fitted polynomials of the finger angles."""

    def __init__(self, model: dict):
        self.m = model
        self.joints = model["joints"]
        self.muscles = model["muscles"]
        self.solve = model["solve"]  # joint indices whose balance the muscles provide
        self.row = {j: i for i, j in enumerate(self.solve)}

    def evaluate(self, q):
        """(lengths, moment arms [muscles x solve joints]) at joint angles q."""
        n = len(self.muscles)
        length = np.zeros(n)
        mom = np.zeros((n, len(self.solve)))
        for i, mu in enumerate(self.muscles):
            x = [(q[v] - 0.5 * (self.joints[v]["lo"] + self.joints[v]["hi"])) /
                 (0.5 * (self.joints[v]["hi"] - self.joints[v]["lo"])) for v in mu["vars"]]
            mono = monomials(x, mu["terms"])
            length[i] = float(mono @ np.array(mu["len"]))
            for j, c in mu["mom"].items():
                mom[i, self.row[int(j)]] = float(mono @ np.array(c))
        return length, mom


def box_least_squares(A, y, upper, effort):
    """Minimise |A u - y|^2 + effort |u|^2 subject to 0 <= u <= upper, exactly.

    An active-set method, written the way lib/muscle/box_solver.dart does it:
    variables sit on a bound or are free; the free ones are solved for exactly;
    a free variable that would leave its range is stopped at the bound; a bound
    variable is released when doing so lowers the cost. Returns (u, worst
    violation of the optimality conditions).
    """
    n = A.shape[1]
    H = A.T @ A + effort * np.eye(n)
    c = A.T @ y
    scale = max(1.0, float(np.abs(c).max()))
    tol = 1e-11 * scale
    u = np.zeros(n)
    state = np.full(n, -1)  # -1 at zero, +1 at its upper bound, 0 free
    locked = upper <= 1e-12  # a muscle with no reach stays at zero
    for _ in range(40 * n):
        g = H @ u - c
        gain = np.where(state == -1, -g, np.where(state == 1, g, 0.0))
        gain[locked] = 0.0
        k = int(np.argmax(gain))
        if gain[k] <= tol:
            break
        state[k] = 0
        for _inner in range(4 * n):
            F = np.flatnonzero(state == 0)
            if F.size == 0:
                break
            B = np.flatnonzero(state != 0)
            z = np.linalg.solve(H[np.ix_(F, F)], c[F] - H[np.ix_(F, B)] @ u[B])
            low, high = z < -1e-13, z > upper[F] + 1e-13
            if not low.any() and not high.any():
                u[F] = np.clip(z, 0.0, upper[F])
                break
            step = np.ones(F.size)
            dz = z - u[F]
            step[low] = (0.0 - u[F][low]) / dz[low]
            step[high] = (upper[F][high] - u[F][high]) / dz[high]
            alpha = float(max(0.0, step.min()))
            u[F] = u[F] + alpha * dz
            for idx, i in enumerate(F):
                if low[idx] and step[idx] <= alpha + 1e-12:
                    u[i], state[i] = 0.0, -1
                elif high[idx] and step[idx] <= alpha + 1e-12:
                    u[i], state[i] = upper[i], 1
    g = H @ u - c
    viol = np.where(u <= 1e-12, np.maximum(-g, 0), np.where(u >= upper - 1e-12, np.maximum(g, 0), np.abs(g)))
    viol[locked] = 0.0
    return u, float(viol.max()) / scale


def least_effort(model: dict, sk: Skeleton, sur: Surrogate, q, tip_forces, effort=1e-2, exact=None):
    """The matrices of the muscle problem and its solution.

    Returns (A, y, upper, load): minimise |A u - y|^2 + effort |u|^2 with
    0 <= u <= upper. u is each muscle's LOAD: its active force as a fraction of
    its peak force. `upper` is the share of peak force the muscle can reach at
    its present length. `tip_forces`: five upward forces on the fingertips,
    newtons. `exact` may supply (lengths, moment arms) from MuJoCo instead of
    the fitted polynomials.
    """
    fk = sk.forward(q)
    need = sk.gravity(fk)
    for k, f in enumerate(tip_forces):
        if f > 0:
            ref = model["landmarks"][model["tips"][k]]
            p = sk.point(fk, ref)
            need = need - sk.jacobian(fk, p, sk.point_body(ref))[2] * f
    length, mom = sur.evaluate(q) if exact is None else exact
    n = len(length)
    f0 = np.array([mu["f0"] for mu in model["muscles"]])
    upper = np.zeros(n)
    pas = np.zeros(n)
    for i, mu in enumerate(model["muscles"]):
        act, pas[i] = muscle_strength(mu, length[i])
        upper[i] = act / mu["f0"]
    # A pulling muscle shortens: its joint torque is -(moment arm) x (pull).
    A = (-mom * f0[:, None]).T
    y = need[model["solve"]] + mom.T @ pas
    load, _ = box_least_squares(A, y, upper, effort)
    return A, y, upper, load
