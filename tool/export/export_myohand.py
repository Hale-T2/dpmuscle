"""Turns the MyoSuite hand model into the table the tablet uses.

Run on a computer (not the tablet), from the project root:

    pip install mujoco==3.17.0 myo-sim==0.2.5 numpy
    python tool/export/export_myohand.py

Writes assets/muscle/myohand.json (the model) and test_data/reference.json
(numbers from MuJoCo that tool/selftest.dart checks the Dart code against).

Why a table: MuJoCo, which simulates the MyoSuite model, is not available on
Android. The tablet needs four things from it, and each is exported here:

  1. the skeleton (bodies, hinge joints, masses), reproduced exactly;
  2. where each muscle runs, for drawing;
  3. each muscle's strength curve (MuJoCo's own formula, reproduced exactly);
  4. each muscle's length and moment arms. These depend on how the tendon
     wraps round the bones, which MuJoCo computes geometrically. Here they are
     sampled over the whole range of finger positions and fitted with
     polynomials. This is the one approximation; its error is measured below
     and stored in the file.

The right hand is exported. The left hand is its mirror image.
The wrist is fixed straight with the palm facing down, as in the PC demo.
"""
from __future__ import annotations

import json
import os
import sys
import time
import warnings

import mujoco
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

import model_math as mm  # noqa: E402
from reference import hand_kin  # noqa: E402
from reference.myo_model import MUSCLE_GROUPS, MyoHands  # noqa: E402

FIT_SAMPLES, TEST_SAMPLES = 40000, 8000
MIN_DEGREE, MAX_DEGREE = 3, 5
GOOD_ENOUGH_MM = 0.05  # stop raising the polynomial degree once moment arms are this close (RMS)
# Weight of muscle effort against unbalanced joint torque. A full load on one muscle "costs" as
# much as 0.1 N m of unbalanced torque. Much smaller weights make the answer chase torque errors
# far below the model's accuracy, and the loads then swing wildly with tiny changes in posture.
EFFORT = 1e-2

# In the MuJoCo model the tendon of the first radial interosseous (RI2) snaps across a wrapping
# surface when the index knuckle is nearly straight: its length jumps by 8 mm and it turns from a
# knuckle flexor into a knuckle extensor. A polynomial cannot follow a jump, and the jump is an
# artefact of the wrapping geometry, not anatomy (the interossei run on the palm side of the
# knuckle's axis). The table is therefore fitted only on positions where the named moment arm has
# the stated sign, and continues that smooth branch everywhere.
SMOOTH_BRANCH = {"RI2": ("mcp2_flexion", -1.0)}

rng = np.random.default_rng(12)


def r(x, digits=10):
    """Round for the JSON file."""
    if isinstance(x, (list, tuple, np.ndarray)):
        return [r(v, digits) for v in x]
    return float(f"{float(x):.{digits}g}")


def main() -> int:
    print("Loading MyoSuite myoHands ...")
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        hands = MyoHands()
    m, d = hands.model, hands.data
    s = hands.sides["r"]
    sfx = "_r"

    # ---------------------------------------------------------------- skeleton
    pro = m.joint("pro_sup" + sfx)
    root = int(m.jnt_bodyid[pro.id])
    base = int(m.body_parentid[root])

    def chain(b):
        out = [b]
        while b != 0:
            b = int(m.body_parentid[b])
            out.append(b)
        return out

    sub = [b for b in range(m.nbody) if root in chain(b)]
    bidx = {b: i for i, b in enumerate(sub)}
    wrist_names = ("pro_sup", "deviation", "flexion")
    joint_ids = [m.joint(n + sfx).id for n in wrist_names] + [int(m.dof_jntid[j]) for j in s.finger_dofs]
    jidx = {j: i for i, j in enumerate(joint_ids)}
    dof_of = [int(m.jnt_dofadr[j]) for j in joint_ids]
    qadr_of = [int(m.jnt_qposadr[j]) for j in joint_ids]
    assert all(int(m.jnt_type[j]) == 3 for j in joint_ids), "only hinge joints are supported"
    assert m.neq == 0 and not np.any(m.jnt_stiffness) and not np.any(m.tendon_stiffness) and not np.any(m.qpos0)
    for b in sub:  # every joint in the exported limb must be one of the 23
        for k in range(int(m.body_jntnum[b])):
            assert int(m.body_jntadr[b]) + k in jidx

    d.qpos[:] = 0
    mujoco.mj_kinematics(m, d)
    rest = [hands.level_pronation, 0.0, 0.0] + [float(v) for v in s.rest]
    model = {
        "format": 1,
        "source": f"MyoSuite myoHands (myo-sim), right hand; MuJoCo {mujoco.__version__}",
        "gravity": float(-m.opt.gravity[2]),
        "effort": EFFORT,
        "base": {"pos": r(d.xpos[base]), "quat": r(d.xquat[base])},
        "bodies": [],
        "joints": [],
    }
    for b in sub:
        par = int(m.body_parentid[b])
        model["bodies"].append({
            "name": m.body(b).name[: -len(sfx)],
            "parent": bidx.get(par, -1),
            "pos": r(m.body_pos[b]), "quat": r(m.body_quat[b]),
            "mass": r(m.body_mass[b]), "com": r(m.body_ipos[b]),
            "joints": [jidx[int(m.body_jntadr[b]) + k] for k in range(int(m.body_jntnum[b]))],
        })
    for i, j in enumerate(joint_ids):
        model["joints"].append({
            "name": m.joint(j).name[: -len(sfx)], "body": bidx[int(m.jnt_bodyid[j])],
            "pos": r(m.jnt_pos[j]), "axis": r(m.jnt_axis[j]),
            "lo": r(m.jnt_range[j][0]), "hi": r(m.jnt_range[j][1]), "rest": r(rest[i]),
        })
    model["landmarks"] = []
    for is_site, idx, _body in s.points:
        if is_site:
            model["landmarks"].append({"body": bidx[int(m.site_bodyid[idx])], "pos": r(m.site_pos[idx])})
        else:
            model["landmarks"].append({"joint": jidx[idx]})
    model["tips"] = [4, 8, 12, 16, 20]
    model["solve"] = [jidx[int(m.dof_jntid[j])] for j in s.solve_dofs]

    # Forearm bones for the drawing: elbow end fixed in space, wrist end on a wrist bone.
    def body_point(name):
        b = m.body(name + sfx).id
        return {"body": bidx[b], "pos": [0.0, 0.0, 0.0]} if b in bidx else {"body": -1, "pos": r(d.xpos[b])}

    model["forearm"] = [[body_point("radius"), body_point("scaphoid")], [body_point("ulna"), body_point("pisiform")]]

    sk = mm.Skeleton(model)
    nq = sk.nq

    def set_pose(q):
        d.qpos[:] = 0
        for i in range(nq):
            d.qpos[qadr_of[i]] = q[i]
        d.qvel[:] = 0
        d.act[:] = 0

    def random_pose(full=True, wrist_free=False):
        q = np.array(rest)
        lo = np.array([j["lo"] for j in model["joints"]])
        hi = np.array([j["hi"] for j in model["joints"]])
        if full:
            q[3:] = rng.uniform(lo[3:], hi[3:])
        else:
            q[3:] = np.clip(q[3:] + rng.normal(0, 0.25, nq - 3), lo[3:], hi[3:])
        if wrist_free:
            q[:3] = rng.uniform(lo[:3], hi[:3])
        return q

    # ------------------------------------------------- 1. skeleton against MuJoCo
    print("\nChecking the plain-arithmetic skeleton against MuJoCo")
    worst = dict(pos=0.0, anchor=0.0, axis=0.0, lm=0.0, grav=0.0, jac=0.0)
    for _ in range(200):
        q = random_pose(wrist_free=True)
        set_pose(q)
        mujoco.mj_forward(m, d)
        fk = sk.forward(q)
        worst["pos"] = max(worst["pos"], np.abs(fk[0] - d.xpos[sub]).max())
        ja = np.array([d.xanchor[j] for j in joint_ids])
        jx = np.array([d.xaxis[j] for j in joint_ids])
        worst["anchor"] = max(worst["anchor"], np.abs(fk[2] - ja).max())
        worst["axis"] = max(worst["axis"], np.abs(fk[3] - jx).max())
        lm = np.array([sk.point(fk, ref) for ref in model["landmarks"]])
        worst["lm"] = max(worst["lm"], np.abs(lm - hands._model_points(s, d)).max())
        worst["grav"] = max(worst["grav"], np.abs(sk.gravity(fk) - d.qfrc_bias[dof_of]).max())
        jac = np.zeros((3, m.nv))
        for k in range(5):
            mujoco.mj_jacSite(m, d, jac, None, int(s.tips[k]))
            ref = model["landmarks"][model["tips"][k]]
            mine = sk.jacobian(fk, sk.point(fk, ref), sk.point_body(ref))
            worst["jac"] = max(worst["jac"], np.abs(mine - jac[:, dof_of]).max())
    print(f"  body positions {worst['pos']:.1e} m, joint pivots {worst['anchor']:.1e} m, axes {worst['axis']:.1e}, "
          f"landmarks {worst['lm']:.1e} m\n  gravity torque {worst['grav']:.1e} N m, fingertip Jacobian {worst['jac']:.1e} m")
    assert max(worst["pos"], worst["anchor"], worst["lm"]) < 1e-8 and worst["grav"] < 1e-8 and worst["jac"] < 1e-8

    # -------------------------------------------------------------- 2. muscles
    names = s.muscle_names
    group_of = {}
    for g, (_, stems) in enumerate(MUSCLE_GROUPS):
        for n in stems:
            group_of[n] = g
    model["groups"] = [label for label, _ in MUSCLE_GROUPS]
    muscles = []
    for i, a in enumerate(s.muscles):
        a = int(a)
        prm = m.actuator_gainprm[a]
        assert np.allclose(prm[:9], m.actuator_biasprm[a][:9])
        f0 = prm[2] if prm[2] >= 0 else prm[3] / max(1e-15, m.actuator_acc0[a])
        t = int(s.tendons[i])
        path = []
        for w in range(int(m.tendon_adr[t]), int(m.tendon_adr[t]) + int(m.tendon_num[t])):
            if int(m.wrap_type[w]) != int(mujoco.mjtWrap.mjWRAP_SITE):
                continue  # wrapping surfaces are left out of the drawing
            site = int(m.wrap_objid[w])
            b = int(m.site_bodyid[site])
            if b in bidx:
                path.append([bidx[b], *r(m.site_pos[site], 7)])
            else:
                path.append([-1, *r(d.site_xpos[site], 7)])
        muscles.append({
            "name": names[i], "group": group_of.get(names[i], -1), "f0": r(f0),
            "lr": r(m.actuator_lengthrange[a]), "range": r(prm[:2]),
            "lmin": r(prm[4]), "lmax": r(prm[5]), "fpmax": r(prm[7]), "path": path,
        })
    model["muscles"] = muscles

    def measure(q):
        """MuJoCo's own muscle lengths, moment arms and forces at pose q."""
        set_pose(q)
        mujoco.mj_forward(m, d)
        passive = -d.actuator_force[s.muscles].copy()
        length = d.actuator_length[s.muscles].copy()
        moment = np.zeros((m.nu, m.nv))
        mujoco.mju_sparse2dense(moment, d.actuator_moment, d.moment_rownnz, d.moment_rowadr, d.moment_colind)
        mom = moment[np.ix_(s.muscles, dof_of)]
        d.act[:] = 1
        mujoco.mj_fwdActuation(m, d)
        active = -d.actuator_force[s.muscles] - passive
        d.act[:] = 0
        return length, mom, active, passive

    print("\nChecking the muscle strength formula against MuJoCo")
    worst_f = 0.0
    for _ in range(300):
        length, _, active, passive = measure(random_pose(wrist_free=True))
        for i, mu in enumerate(muscles):
            a, p = mm.muscle_strength(mu, length[i])
            worst_f = max(worst_f, abs(a - active[i]), abs(p - passive[i]))
    print(f"  worst difference {worst_f:.1e} N")
    assert worst_f < 1e-6

    # ----------------------------------------------------- 3. polynomial fits
    print(f"\nSampling {FIT_SAMPLES + TEST_SAMPLES} finger positions in MuJoCo ...")
    t0 = time.time()
    n_all = FIT_SAMPLES + TEST_SAMPLES
    Q = np.zeros((n_all, nq))
    Ls = np.zeros((n_all, len(muscles)))
    Ms = np.zeros((n_all, len(muscles), nq))
    for k in range(n_all):
        Q[k] = random_pose(full=(k % 4 != 0))  # three in four anywhere, one in four near a playing hand
        Ls[k], Ms[k], _, _ = measure(Q[k])
    print(f"  done in {time.time() - t0:.0f} s")
    lo = np.array([j["lo"] for j in model["joints"]])
    hi = np.array([j["hi"] for j in model["joints"]])
    X = (Q - 0.5 * (lo + hi)) / (0.5 * (hi - lo))
    solve = model["solve"]
    table = []
    branch = {}
    for i, mu in enumerate(muscles):
        moves = np.abs(Ms[:, i, :]).max(axis=0)
        variables = [j for j in range(3, nq) if moves[j] > 1e-7]
        outputs = [j for j in solve if moves[j] > 1e-7]
        keep = np.ones(n_all, dtype=bool)
        if mu["name"] in SMOOTH_BRANCH:
            jname, sign = SMOOTH_BRANCH[mu["name"]]
            jb = [j["name"] for j in model["joints"]].index(jname)
            keep = np.sign(Ms[:, i, jb]) == sign
            mu["branch_share"] = r(float(np.mean(keep)), 3)
            branch[mu["name"]] = (jb, sign)
        fit_rows = np.flatnonzero(keep[:FIT_SAMPLES])
        test_rows = FIT_SAMPLES + np.flatnonzero(keep[FIT_SAMPLES:])
        best = None
        for degree in range(0 if not variables else MIN_DEGREE, MAX_DEGREE + 1):
            terms = mm.all_terms(len(variables), degree)
            B = np.ones((n_all, len(terms)))
            for c, t in enumerate(terms):
                for v, e in zip(variables, t):
                    if e:
                        B[:, c] *= X[:, v] ** e
            coef_len, *_ = np.linalg.lstsq(B[fit_rows], Ls[fit_rows, i], rcond=None)
            coef_mom = {j: np.linalg.lstsq(B[fit_rows], Ms[fit_rows, i, j], rcond=None)[0] for j in outputs}
            err_len = B[test_rows] @ coef_len - Ls[test_rows, i]
            err_mom = (np.concatenate([B[test_rows] @ coef_mom[j] - Ms[test_rows, i, j] for j in outputs])
                       if outputs else np.zeros(1))
            rms = float(np.sqrt(np.mean(err_mom ** 2))) * 1000
            best = (degree, terms, coef_len, coef_mom, float(np.sqrt(np.mean(err_len ** 2))) * 1000, rms,
                    float(np.abs(err_mom).max()) * 1000)
            if rms < GOOD_ENOUGH_MM or not variables:
                break
        degree, terms, coef_len, coef_mom, e_len, e_rms, e_max = best
        mu["vars"] = variables
        mu["terms"] = [list(t) for t in terms]
        mu["len"] = r(coef_len, 9)
        mu["mom"] = {str(j): r(coef_mom[j], 8) for j in outputs}
        big = float(np.abs(Ms[:, i, :][:, outputs]).max()) * 1000 if outputs else 0.0
        table.append((mu["name"], len(variables), degree, len(terms), e_len, e_rms, e_max, big))
    print("\nPolynomial fit of each muscle (errors on positions not used for fitting)")
    print("  muscle   angles degree terms  length RMS  moment-arm RMS / worst  (largest arm)")
    for n, nv, dg, nt, el, er, ex, big in table:
        print(f"  {n:8s} {nv:4d} {dg:6d} {nt:5d}  {el:7.3f} mm  {er:7.3f} / {ex:6.2f} mm   ({big:5.1f} mm)")
        assert er < 0.3, f"{n}: poor fit, look for a jump in its tendon path"
    for n, (jb, sign) in branch.items():
        share = next(mu["branch_share"] for mu in muscles if mu["name"] == n)
        print(f"  {n}: fitted on the {share * 100:.0f}% of positions where its tendon stays on one side (see SMOOTH_BRANCH)")
    model["fit"] = {
        "samples": FIT_SAMPLES, "tested_on": TEST_SAMPLES,
        "moment_arm_rms_mm": r(float(np.sqrt(np.mean([t[5] ** 2 for t in table]))), 3),
        "moment_arm_worst_mm": r(max(t[6] for t in table), 3),
        "length_rms_mm": r(float(np.sqrt(np.mean([t[4] ** 2 for t in table]))), 3),
    }
    sur = mm.Surrogate(model)

    # ------------------------------------- 4. effect on the muscle estimate itself
    print("\nMuscle load estimate: fitted table against MuJoCo's exact geometry")
    cases = []
    for k in range(1500):
        q = random_pose(full=(k % 3 == 0))
        f = np.zeros(5)
        for _ in range(int(rng.integers(0, 3))):
            f[int(rng.integers(0, 5))] = float(rng.uniform(0.5, 12.0))
        length, mom, _, _ = measure(q)
        _, _, _, a_ex = mm.least_effort(model, sk, sur, q, f, EFFORT, exact=(length, mom[:, solve]))
        A, y, upper, a = mm.least_effort(model, sk, sur, q, f, EFFORT)
        on_branch = all(np.sign(mom[names.index(n), jb]) == sign for n, (jb, sign) in branch.items())
        cases.append((q, f, a_ex, a, A, y, k % 3 == 0, on_branch, upper))
    off = [c for c in cases if not c[7]]
    print(f"  {len(off)} of {len(cases)} test positions have RI2 on the other side of its jump in MuJoCo; they are compared separately.")
    for label, pick, branch_ok in (("near a playing hand", False, True), ("anywhere in the joint ranges", True, True),
                                   ("positions beyond the RI2 jump", None, False)):
        chosen = [c for c in cases if c[7] == branch_ok and (pick is None or c[6] == pick)]
        if not chosen:
            continue
        diff = np.array([np.abs(c[3] - c[2]) for c in chosen])
        grp = []
        for c in chosen:
            for g in range(len(model["groups"])):
                idx = [i for i, mu in enumerate(muscles) if mu["group"] == g]
                grp.append(abs(c[3][idx].max() - c[2][idx].max()))
        grp = np.array(grp)
        print(f"  {label}: muscle load differs by {np.mean(diff) * 100:.2f}% of peak force on average, "
              f"95% under {np.percentile(diff, 95) * 100:.2f}%, worst {diff.max() * 100:.1f}%;\n"
              f"      group bars: 95% under {np.percentile(grp, 95) * 100:.2f}%, worst {grp.max() * 100:.1f}%")
        key = "beyond_jump" if not branch_ok else ("playing" if not pick else "anywhere")
        model["fit"][f"load_p95_{key}"] = r(float(np.percentile(diff, 95)), 3)
        model["fit"][f"load_worst_{key}"] = r(float(diff.max()), 3)
        model["fit"][f"group_p95_{key}"] = r(float(np.percentile(grp, 95)), 3)
        model["fit"][f"group_worst_{key}"] = r(float(grp.max()), 3)

    # The exact-geometry route must agree with the PC demo's own solver.
    worst_pc = 0.0
    for q, f, a_ex, *_ in cases[:150]:
        s.q = np.array(q[3:])
        hands.set_display_pose()
        ref = hands.solve({"r": f})["r"]
        worst_pc = max(worst_pc, float(np.abs(ref - a_ex).max()))
    print(f"  plain-arithmetic route against the PC demo's solver on 150 cases: worst difference {worst_pc * 100:.3f}% of peak force")

    # ------------------------------------------------------------ 5. write files
    os.makedirs(os.path.join(ROOT, "assets", "muscle"), exist_ok=True)
    os.makedirs(os.path.join(ROOT, "test_data"), exist_ok=True)
    out = os.path.join(ROOT, "assets", "muscle", "myohand.json")
    with open(out, "w") as fh:
        json.dump(model, fh, separators=(",", ":"))
    print(f"\nWrote {out} ({os.path.getsize(out) / 1024:.0f} kB)")

    # Reference numbers for the Dart self-test.
    ref = {"fk": [], "strength": [], "surrogate": [], "solve": [], "fit": []}
    for _ in range(12):
        q = random_pose(wrist_free=True)
        set_pose(q)
        mujoco.mj_forward(m, d)
        jac = np.zeros((3, m.nv))
        tips = []
        for k in range(5):
            mujoco.mj_jacSite(m, d, jac, None, int(s.tips[k]))
            tips.append(r(jac[2, dof_of], 12))
        ref["fk"].append({"q": r(q, 12), "landmarks": r(hands._model_points(s, d).ravel(), 12),
                          "gravity": r(d.qfrc_bias[dof_of], 12), "tip_jac_z": tips})
    for _ in range(6):
        length, _, active, passive = measure(random_pose(wrist_free=True))
        ref["strength"].append({"length": r(length, 12), "active": r(active, 12), "passive": r(passive, 12)})
    for _ in range(10):
        q = random_pose()
        length, mom = sur.evaluate(q)
        exact_len, exact_mom, _, _ = measure(q)
        ref["surrogate"].append({"q": r(q, 12), "length": r(length, 12), "moment": r(mom.ravel(), 12),
                                 "mujoco_length": r(exact_len, 12), "mujoco_moment": r(exact_mom[:, solve].ravel(), 12)})
    for q, f, a_ex, a, A, y, _full, _on, upper in [c for c in cases if c[7]][:60]:
        ref["solve"].append({"q": r(q, 12), "forces": r(f, 12), "A": r(A.ravel(), 12), "y": r(y, 12),
                             "upper": r(upper, 12), "load": r(a, 9), "mujoco_load": r(a_ex, 9)})
    palm0 = None
    for _ in range(15):
        q = random_pose(full=False)
        fk = sk.forward(q)
        lm = np.array([sk.point(fk, p) for p in model["landmarks"]])
        palm = hand_kin.to_palm(lm)
        palm0 = palm if palm0 is None else palm0
        ref["fit"].append({"q": r(q, 12), "palm": r(palm.ravel(), 12)})
    ref["curl_sign"] = float(np.sign(hand_kin.curl_indicator(palm0)))
    out = os.path.join(ROOT, "test_data", "reference.json")
    with open(out, "w") as fh:
        json.dump(ref, fh, separators=(",", ":"))
    print(f"Wrote {out} ({os.path.getsize(out) / 1024:.0f} kB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
