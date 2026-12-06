"""The MyoSuite two-hand muscle model: posing it from tracked landmarks and
estimating which muscles a posture and a key force call for.

What this is and is not
-----------------------
The model (MyoSuite "myoHands": 23 joints and 39 muscles per side, simulated
in MuJoCo) is posed to match the tracked fingers. For that posture, and for the
force each note needed at the fingertip, we ask: which muscle loads
balance gravity and the key's push with the least total effort?

That is a textbook static estimate. It shows which muscles the task REQUIRES,
not what a particular player actually does: tension, co-contraction (pulling
with opposing muscles at once) and inefficient technique are invisible to it,
and the hand is a generic adult hand, not the player's. Treat the picture as
an illustration of the mechanics, good for showing which muscle groups a
movement loads, and not as a measurement.
"""
from __future__ import annotations

import warnings
from dataclasses import dataclass, field

import mujoco
import numpy as np

from . import hand_kin

SIDES = ("r", "l")

# Muscle groups for the bar display: name -> muscle name stems (side suffix added).
MUSCLE_GROUPS = (
    ("Finger flexors", ("FDS2", "FDS3", "FDS4", "FDS5", "FDP2", "FDP3", "FDP4", "FDP5")),
    ("Finger extensors", ("EDC2", "EDC3", "EDC4", "EDC5", "EDM", "EIP")),
    ("Wrist flexors", ("FCR", "FCU", "PL")),
    ("Wrist extensors", ("ECRL", "ECRB", "ECU")),
    ("Thumb muscles", ("FPL", "EPL", "EPB", "APL", "OP")),
    ("Small hand muscles", ("RI2", "RI3", "RI4", "RI5", "LU_RB2", "LU_RB3", "LU_RB4", "LU_RB5",
                            "UI_UB2", "UI_UB3", "UI_UB4", "UI_UB5")),
)

MUSCLE_FULL_NAMES = {
    "ECRL": "extensor carpi radialis longus", "ECRB": "extensor carpi radialis brevis",
    "ECU": "extensor carpi ulnaris", "FCR": "flexor carpi radialis", "FCU": "flexor carpi ulnaris",
    "PL": "palmaris longus", "PT": "pronator teres", "PQ": "pronator quadratus",
    "FDS": "flexor digitorum superficialis", "FDP": "flexor digitorum profundus",
    "EDC": "extensor digitorum", "EDM": "extensor digiti minimi", "EIP": "extensor indicis",
    "EPL": "extensor pollicis longus", "EPB": "extensor pollicis brevis",
    "FPL": "flexor pollicis longus", "APL": "abductor pollicis longus", "OP": "opponens pollicis",
    "RI": "radial interosseous", "LU_RB": "lumbrical", "UI_UB": "ulnar interosseous",
}

# Landmark -> model point: ("joint", joint stem) uses the joint's pivot,
# ("site", site stem) a marked fingertip.
_LANDMARKS = (
    ("joint", "flexion"),
    ("joint", "cmc_flexion"), ("joint", "mp_flexion"), ("joint", "ip_flexion"), ("site", "THtip"),
    ("joint", "mcp2_flexion"), ("joint", "pm2_flexion"), ("joint", "md2_flexion"), ("site", "IFtip"),
    ("joint", "mcp3_flexion"), ("joint", "pm3_flexion"), ("joint", "md3_flexion"), ("site", "MFtip"),
    ("joint", "mcp4_flexion"), ("joint", "pm4_flexion"), ("joint", "md4_flexion"), ("site", "RFtip"),
    ("joint", "mcp5_flexion"), ("joint", "pm5_flexion"), ("joint", "md5_flexion"), ("site", "LFtip"),
)
_TIP_SITES = ("THtip", "IFtip", "MFtip", "RFtip", "LFtip")
_WRIST_JOINTS = ("pro_sup", "deviation", "flexion")

# Forearm turned palm-down, as at a keyboard (radians of pronation).
PIANO_PRONATION = 1.40

# A relaxed, curved "piano hand" used as the starting guess and resting pose (degrees).
_REST_DEG = {
    "cmc_flexion": 10, "cmc_abduction": 15, "mp_flexion": 5, "ip_flexion": -15,
    "mcp_flexion": 30, "mcp_abduction": 0, "pm_flexion": 35, "md_flexion": 20,
}


@dataclass
class _Side:
    name: str
    finger_dofs: np.ndarray  # 20 finger joints (velocity indices)
    finger_qpos: np.ndarray
    solve_dofs: np.ndarray  # joints whose balance the muscles must provide
    wrist_qpos: dict
    lo: np.ndarray
    hi: np.ndarray
    rest: np.ndarray
    muscles: np.ndarray  # actuator ids
    tendons: np.ndarray  # tendon id of each muscle
    muscle_names: list
    points: list  # (is_site, id, body id) for the 21 landmarks
    tips: np.ndarray  # site ids of the five fingertips
    groups: list = field(default_factory=list)  # (label, indices into `muscles`)
    palm_rot: np.ndarray | None = None
    curl_sign: float = 1.0
    q: np.ndarray | None = None  # current finger angles (radians)


def box_least_squares(A: np.ndarray, y: np.ndarray, upper: np.ndarray, effort: float) -> np.ndarray:
    """Minimises |A u - y|^2 + effort |u|^2 subject to 0 <= u <= upper, exactly.

    An active-set method: variables sit on a bound or are free; the free ones
    are solved for exactly; a free variable that would leave its range is
    stopped at the bound; a bound variable is released when that lowers the
    cost. (SciPy's bounded solver was tried first and stopped short of the
    optimum in about one case in eight.)
    """
    n = A.shape[1]
    H = A.T @ A + effort * np.eye(n)
    c = A.T @ y
    tol = 1e-11 * max(1.0, float(np.abs(c).max()))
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
    return u


class MyoHands:
    """Loads the model once and serves posing, muscle estimates and drawing."""

    def __init__(self, effort_weight: float = 1e-2):
        import myo_sim

        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            self.model, self.data = myo_sim.load("myohands")
        m = self.model
        m.vis.global_.offwidth = max(int(m.vis.global_.offwidth), 1920)
        m.vis.global_.offheight = max(int(m.vis.global_.offheight), 1080)
        self.ik_data = mujoco.MjData(m)  # wrists kept straight: the palm frame never moves
        self.effort_weight = effort_weight
        self.sides = {s: self._build_side(s) for s in SIDES}
        self._jac = np.zeros((3, m.nv))
        prm = m.actuator_gainprm
        self.peak_force = np.where(prm[:, 2] >= 0, prm[:, 2], prm[:, 3] / np.maximum(m.actuator_acc0, 1e-15))
        self._base_width = float(np.median(m.tendon_width))
        self._base_rgba = m.tendon_rgba.copy()
        self._hide_everything_but_forearms()
        for s in self.sides.values():
            self._calibrate_side(s)
        self.level_pronation = self._find_level_pronation()
        self.set_display_pose()

    # ------------------------------------------------------------------ setup

    def _build_side(self, side: str) -> _Side:
        m = self.model
        sfx = "_" + side
        joints = [m.joint(j) for j in range(m.njnt) if m.joint(j).name.endswith(sfx)]
        wrist = {n: m.joint(n + sfx) for n in _WRIST_JOINTS}
        wrist_ids = {j.id for j in wrist.values()}
        fingers = [j for j in joints if j.id not in wrist_ids]
        if len(fingers) != 20:
            raise RuntimeError(f"expected 20 finger joints on side {side}, found {len(fingers)}")
        finger_dofs = np.array([int(j.dofadr[0]) for j in fingers])
        finger_qpos = np.array([int(j.qposadr[0]) for j in fingers])
        lo = np.array([float(j.range[0]) for j in fingers])
        hi = np.array([float(j.range[1]) for j in fingers])
        rest = np.zeros(20)
        for i, j in enumerate(fingers):
            stem = j.name[: -len(sfx)]
            key = stem if stem in _REST_DEG else "".join(c for c in stem if not c.isdigit())
            rest[i] = np.radians(_REST_DEG.get(key, 0.0))
        rest = np.clip(rest, lo, hi)
        # Forearm rotation is held by muscles above the elbow that this model does not have,
        # so its balance is not asked of the hand muscles.
        # Sideways torque at the four finger knuckles is left to the joint's own ligaments, which
        # are taut when the knuckle is bent; asking the small hand muscles for it overloads them.
        balanced = [int(j.dofadr[0]) for j in fingers if not (j.name.startswith("mcp") and "abduction" in j.name)]
        solve = np.array([int(wrist["deviation"].dofadr[0]), int(wrist["flexion"].dofadr[0]), *balanced])
        muscles = np.array([a for a in range(m.nu) if m.actuator(a).name.endswith(sfx)])
        names = [m.actuator(int(a)).name[: -len(sfx)] for a in muscles]
        tendons = np.array([int(m.actuator_trnid[a, 0]) for a in muscles])
        points = []
        for kind, stem in _LANDMARKS:
            if kind == "joint":
                j = m.joint(stem + sfx)
                points.append((False, j.id, int(m.jnt_bodyid[j.id])))
            else:
                s = m.site(stem + sfx)
                points.append((True, s.id, int(m.site_bodyid[s.id])))
        tips = np.array([m.site(t + sfx).id for t in _TIP_SITES])
        groups = []
        for label, stems in MUSCLE_GROUPS:
            idx = [names.index(n) for n in stems if n in names]
            groups.append((label, np.array(idx, dtype=int)))
        return _Side(
            name=side, finger_dofs=finger_dofs, finger_qpos=finger_qpos, solve_dofs=solve,
            wrist_qpos={n: int(j.qposadr[0]) for n, j in wrist.items()},
            lo=lo, hi=hi, rest=rest, muscles=muscles, tendons=tendons, muscle_names=names,
            points=points, tips=tips, groups=groups, q=rest.copy(),
        )

    def _hide_everything_but_forearms(self) -> None:
        m = self.model
        keep = ("ulna", "radius", "lunate", "scaphoid", "pisiform", "triquetrum", "capitate", "trapezium",
                "trapezoid", "hamate", "mc_", "proxph", "midph", "distph", "thumb")
        for g in range(m.ngeom):
            body = m.body(int(m.geom_bodyid[g])).name
            if not any(k in body for k in keep):
                m.geom_rgba[g, 3] = 0.0

    def _model_points(self, side: _Side, data: mujoco.MjData) -> np.ndarray:
        out = np.empty((21, 3))
        for i, (is_site, idx, _) in enumerate(side.points):
            out[i] = data.site_xpos[idx] if is_site else data.xanchor[idx]
        return out

    def _calibrate_side(self, side: _Side) -> None:
        """Fixes the palm frame of the model hand and learns which way its fingers curl."""
        m, d = self.model, self.ik_data
        d.qpos[:] = 0
        d.qpos[side.finger_qpos] = side.rest
        mujoco.mj_kinematics(m, d)
        pts = self._model_points(side, d)
        side.palm_rot = hand_kin.palm_frame(pts)
        side.curl_sign = float(np.sign(hand_kin.curl_indicator((pts - pts[0]) @ side.palm_rot.T))) or 1.0

    def _find_level_pronation(self) -> float:
        """Forearm rotation that lays the palm flat over the keys (palm facing straight down)."""
        m, d = self.model, self.ik_data
        s = self.sides["r"]
        best, best_z = PIANO_PRONATION, -1.0
        for angle in np.linspace(0.9, 1.57, 68):
            d.qpos[:] = 0
            d.qpos[s.finger_qpos] = s.rest
            d.qpos[s.wrist_qpos["pro_sup"]] = angle
            mujoco.mj_kinematics(m, d)
            z = abs(float(hand_kin.palm_frame(self._model_points(s, d))[2, 2]))
            if z > best_z:
                best, best_z = float(angle), z
        d.qpos[:] = 0
        mujoco.mj_kinematics(m, d)
        return best

    def set_display_pose(self, pronation: float | None = None, wrist_flexion: float = 0.0,
                         wrist_deviation: float = 0.0) -> None:
        """Forearm and wrist pose used for drawing and for gravity (radians)."""
        if pronation is None:
            pronation = self.level_pronation
        for s in self.sides.values():
            self.data.qpos[s.wrist_qpos["pro_sup"]] = pronation
            self.data.qpos[s.wrist_qpos["flexion"]] = wrist_flexion
            self.data.qpos[s.wrist_qpos["deviation"]] = wrist_deviation

    # ----------------------------------------------------------------- posing

    def which_side(self, palm_points: np.ndarray) -> tuple[str | None, float]:
        """Left or right, read from the shape itself: fingers curl toward the palm.
        Returns (side or None when the hand is too flat to tell, strength)."""
        c = hand_kin.curl_indicator(palm_points)
        if abs(c) < 0.08:
            return None, abs(c)
        return ("r" if np.sign(c) == self.sides["r"].curl_sign else "l"), abs(c)

    def landmarks(self, side: str, q: np.ndarray | None = None) -> np.ndarray:
        """The model hand's own 21 landmarks in its palm frame (metres), for
        finger angles `q` (default: the current ones). Used by the self-tests
        and the synthetic player."""
        s = self.sides[side]
        d = self.ik_data
        d.qpos[s.finger_qpos] = s.q if q is None else q
        mujoco.mj_kinematics(self.model, d)
        pts = self._model_points(s, d)
        return (pts - pts[0]) @ s.palm_rot.T

    def fit(self, side: str, palm_points: np.ndarray, iterations: int = 3) -> np.ndarray:
        """Turns the model's fingers until its bones point the way the tracked
        ones do. Starts from the previous answer, so a few steps per frame are
        enough. Bone DIRECTIONS are matched, not positions, so a hand larger or
        smaller than the model's does not bias the angles."""
        s = self.sides[side]
        m, d = self.model, self.ik_data
        target = hand_kin.bone_directions(palm_points)
        q = s.q.copy()
        nb = len(hand_kin.BONES)
        J = np.zeros((nb * 3, 20))
        r = np.zeros(nb * 3)
        jac = self._jac
        pt_jac = np.zeros((21, 3, 20))
        for _ in range(iterations):
            d.qpos[s.finger_qpos] = q
            mujoco.mj_kinematics(m, d)
            mujoco.mj_comPos(m, d)
            pts = self._model_points(s, d)
            for i in range(1, 21):
                mujoco.mj_jac(m, d, jac, None, pts[i], s.points[i][2])
                pt_jac[i] = s.palm_rot @ jac[:, s.finger_dofs]
            local = (pts - pts[0]) @ s.palm_rot.T
            for k, (a, b) in enumerate(hand_kin.BONES):
                v = local[b] - local[a]
                length = max(float(np.linalg.norm(v)), 1e-6)
                u = v / length
                proj = (np.eye(3) - np.outer(u, u)) / length
                J[k * 3:k * 3 + 3] = proj @ (pt_jac[b] - pt_jac[a])
                r[k * 3:k * 3 + 3] = u - target[k]
            H = J.T @ J + 2e-3 * np.eye(20)
            g = J.T @ r + 1e-3 * (q - s.rest)
            q = np.clip(q - np.linalg.solve(H, g), s.lo, s.hi)
        s.q = q
        return q

    def relax(self, side: str, rate: float = 0.1) -> None:
        """Lets an untracked hand drift back to its resting shape."""
        s = self.sides[side]
        s.q = s.q + rate * (s.rest - s.q)

    # ---------------------------------------------------------------- muscles

    def solve(self, tip_forces: dict | None = None) -> dict:
        """Least-effort muscle loads (0..1) for the current posture.

        A muscle's LOAD is the force it actively produces, as a fraction of the
        greatest force it can ever produce (its peak force at its best length).
        A muscle that is slack or over-stretched at the current finger position
        can reach only part of that, so its load is capped accordingly.

        `tip_forces` maps side -> five key reaction forces in newtons, thumb to
        little finger. A pressed key pushes the fingertip UP with the force the
        finger puts into it. Returns side -> loads in `muscle_names` order.
        """
        m, d = self.model, self.data
        for s in self.sides.values():
            d.qpos[s.finger_qpos] = s.q
        d.qvel[:] = 0
        d.act[:] = 0
        d.ctrl[:] = 0
        mujoco.mj_forward(m, d)
        need = d.qfrc_bias - d.qfrc_passive  # gravity to be held up, less what joint springs carry
        passive = d.actuator_force.copy()  # stretched muscles pull even when switched off
        moment = np.zeros((m.nu, m.nv))
        mujoco.mju_sparse2dense(moment, d.actuator_moment, d.moment_rownnz, d.moment_rowadr, d.moment_colind)
        for name, s in self.sides.items():
            f = None if tip_forces is None else tip_forces.get(name)
            if f is None:
                continue
            for k in range(5):
                if f[k] > 0:
                    mujoco.mj_jacSite(m, d, self._jac, None, int(s.tips[k]))
                    need = need - self._jac[2] * float(f[k])  # upward push on the fingertip
        d.act[:] = 1
        mujoco.mj_fwdActuation(m, d)
        reach = np.clip((passive - d.actuator_force) / self.peak_force, 0.0, 1.0)  # share of peak force available here
        d.act[:] = 0
        out = {}
        for name, s in self.sides.items():
            mom = moment[np.ix_(s.muscles, s.solve_dofs)]  # (muscles, joints)
            A = (-mom * self.peak_force[s.muscles, None]).T  # a pulling muscle shortens
            y = need[s.solve_dofs] - mom.T @ passive[s.muscles]
            out[name] = box_least_squares(A, y, reach[s.muscles], self.effort_weight)
        return out

    def group_levels(self, side: str, loads: np.ndarray) -> list:
        """(label, highest load in the group) for the bar display."""
        return [(label, float(loads[idx].max()) if len(idx) else 0.0) for label, idx in self.sides[side].groups]

    def strongest(self, side: str, loads: np.ndarray, count: int = 3) -> list:
        s = self.sides[side]
        order = np.argsort(-loads)[:count]
        return [(s.muscle_names[i], float(loads[i])) for i in order]

    # ---------------------------------------------------------------- drawing

    def paint(self, loads: dict, gamma: float = 0.5) -> None:
        """Colours and thickens each muscle by its load: cool grey at
        rest, through yellow, to red. Playing uses a small share of a muscle's
        strength, so the scale is stretched (gamma) to keep light work visible."""
        m = self.model
        for name, s in self.sides.items():
            a = np.clip(loads.get(name, np.zeros(len(s.muscles))), 0, 1) ** gamma
            for i, t in enumerate(s.tendons):
                m.tendon_rgba[t] = _heat(float(a[i]))
                m.tendon_width[t] = self._base_width * (1.3 + 3.2 * float(a[i]))


def _heat(x: float) -> np.ndarray:
    stops = ((0.0, (0.42, 0.50, 0.62)), (0.35, (0.98, 0.85, 0.25)), (0.7, (1.0, 0.45, 0.1)), (1.0, (0.95, 0.08, 0.08)))
    for (x0, c0), (x1, c1) in zip(stops, stops[1:]):
        if x <= x1:
            t = (x - x0) / (x1 - x0)
            c = [c0[i] + t * (c1[i] - c0[i]) for i in range(3)]
            return np.array([*c, 0.55 + 0.45 * x])
    return np.array([*stops[-1][1], 1.0])


class HandRenderer:
    """Draws each forearm and hand in its own half of the picture, left arm on
    the left, as the player sees them: from above (back of the hand, where the
    extensors run) or from below (palm side, where the flexors run)."""

    def __init__(self, hands: MyoHands, width: int = 800, height: int = 548):
        self.hands = hands
        self.half = width // 2
        self.renderer = mujoco.Renderer(hands.model, height, self.half)
        self.cameras = {}
        for side, x in (("l", 0.185), ("r", -0.185)):
            cam = mujoco.MjvCamera()
            mujoco.mjv_defaultFreeCamera(hands.model, cam)
            cam.lookat[:] = (x, -0.43, 1.47)
            cam.distance, cam.azimuth, cam.elevation = 0.50, -90, -72
            self.cameras[side] = cam
        self.option = mujoco.MjvOption()
        mujoco.mjv_defaultOption(self.option)
        self.option.geomgroup[:] = (1, 0, 0, 0, 0, 0)
        self.option.sitegroup[:] = (0, 0, 0, 0, 0, 0)
        self.option.flags[mujoco.mjtVisFlag.mjVIS_ACTIVATION] = 0

    @property
    def from_below(self) -> bool:
        return self.cameras["l"].elevation > 0

    def flip(self) -> None:
        for cam in self.cameras.values():
            cam.elevation = -cam.elevation

    def orbit(self, d_azimuth: float = 0.0, d_elevation: float = 0.0, zoom: float = 1.0) -> None:
        for side, cam in self.cameras.items():
            cam.azimuth += d_azimuth if side == "l" else -d_azimuth  # the two arms turn as mirror images
            e = abs(cam.elevation) + d_elevation
            cam.elevation = float(np.clip(e, 10, 89)) * (1 if cam.elevation > 0 else -1)
            cam.distance = float(np.clip(cam.distance * zoom, 0.25, 1.2))

    def render(self) -> np.ndarray:
        """RGB image of the current posture and muscle colours."""
        parts = []
        for side in ("l", "r"):
            self.renderer.update_scene(self.hands.data, camera=self.cameras[side], scene_option=self.option)
            parts.append(self.renderer.render().copy())
        return np.hstack(parts)

    def close(self) -> None:
        try:
            self.renderer.close()
        except Exception:
            pass
