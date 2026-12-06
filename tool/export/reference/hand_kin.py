"""Geometry of one tracked hand: 21 landmarks in the MediaPipe layout.

Landmark numbers: 0 wrist; 1-4 thumb (base, knuckle, last joint, tip);
5-8 index, 9-12 middle, 13-16 ring, 17-20 little finger (knuckle, middle
joint, last joint, tip).
"""
from __future__ import annotations

import numpy as np

TIPS = (4, 8, 12, 16, 20)
KNUCKLES = (2, 5, 9, 13, 17)
FINGER_NAMES = ("thumb", "index", "middle", "ring", "little")

# Bones used to match the tracked hand to the muscle model: (from, to).
BONES = (
    (1, 2), (2, 3), (3, 4),
    (5, 6), (6, 7), (7, 8),
    (9, 10), (10, 11), (11, 12),
    (13, 14), (14, 15), (15, 16),
    (17, 18), (18, 19), (19, 20),
)
_BONE_FROM = np.array([b[0] for b in BONES])
_BONE_TO = np.array([b[1] for b in BONES])

# Lines drawn between landmarks for the on-screen skeleton.
SKELETON = (
    (0, 1), (1, 2), (2, 3), (3, 4),
    (0, 5), (5, 6), (6, 7), (7, 8),
    (5, 9), (9, 10), (10, 11), (11, 12),
    (9, 13), (13, 14), (14, 15), (15, 16),
    (13, 17), (17, 18), (18, 19), (19, 20), (0, 17),
)


def _unit(v: np.ndarray) -> np.ndarray:
    n = float(np.linalg.norm(v))
    return v / n if n > 1e-12 else v


def palm_frame(points: np.ndarray) -> np.ndarray:
    """Rotation whose rows are the palm's own axes: across the knuckles,
    along the middle metacarpal, and through the palm.

    The same construction is applied to the tracked hand and to the model
    hand, so coordinates in this frame can be compared directly. Which way
    the third axis points (out of the palm or out of the back of the hand)
    depends on whether the hand is a left or a right one.
    """
    o = points[0]
    along = _unit(points[9] - o)
    normal = _unit(np.cross(points[5] - o, points[17] - o))
    across = _unit(np.cross(along, normal))
    through = np.cross(across, along)
    return np.stack([across, along, through])


def to_palm(points: np.ndarray) -> np.ndarray:
    """Landmarks relative to the wrist, in the palm's own axes."""
    return (points - points[0]) @ palm_frame(points).T


def bone_directions(palm_points: np.ndarray) -> np.ndarray:
    """Unit direction of each of the 15 finger bones, shape (15, 3)."""
    b = palm_points[_BONE_TO] - palm_points[_BONE_FROM]
    n = np.linalg.norm(b, axis=1, keepdims=True)
    return b / np.maximum(n, 1e-9)


def curl_indicator(palm_points: np.ndarray) -> float:
    """How far the fingertips sit to one side of the palm plane, in palm
    lengths. Its SIGN tells a left hand from a right one, because fingers
    only curl toward the palm; near zero (a flat hand) it says nothing."""
    palm = max(float(np.linalg.norm(palm_points[9])), 1e-6)
    tips = palm_points[list(TIPS[1:]), 2] - palm_points[list(KNUCKLES[1:]), 2]
    return float(np.mean(tips)) / palm


class PointFilter:
    """One Euro filter for the 21 landmarks: steady when the hand is still, low
    lag when it moves fast. Same form and default numbers as dptutor's live filter."""

    def __init__(self, min_cutoff: float = 3.0, beta: float = 40.0, d_cutoff: float = 1.0):
        self.min_cutoff, self.beta, self.d_cutoff = min_cutoff, beta, d_cutoff
        self._x = None
        self._dx = None
        self._t = 0.0

    @staticmethod
    def _alpha(cutoff, dt):
        tau = 1.0 / (2 * np.pi * cutoff)
        return 1.0 / (1.0 + tau / dt)

    def reset(self) -> None:
        self._x = None

    def apply(self, points: np.ndarray, t: float) -> np.ndarray:
        if self._x is None or t - self._t > 0.5:
            self._x = points.astype(float).copy()
            self._dx = np.zeros_like(self._x)
            self._t = t
            return self._x.copy()
        dt = max(t - self._t, 1e-3)
        self._t = t
        dx = (points - self._x) / dt
        self._dx += self._alpha(self.d_cutoff, dt) * (dx - self._dx)
        self._x += self._alpha(self.min_cutoff + self.beta * np.abs(self._dx), dt) * (points - self._x)
        return self._x.copy()


class PalmTracker:
    """Fingertip heights above the palm, measured against a palm direction that
    is averaged over a few frames. The palm turns slowly and the fingers move
    fast, so steadying the palm removes most tracking jitter from the fingertip
    speeds without slowing them down."""

    def __init__(self, time_constant: float = 0.06):
        self.time_constant = time_constant
        self._normal = None
        self._t = 0.0

    def press(self, points: np.ndarray, t: float, palmar_sign: float) -> np.ndarray:
        """Five fingertip heights (metres), positive toward the palm side."""
        normal = palm_frame(points)[2]
        if self._normal is None or t - self._t > 0.5:
            self._normal = normal
        else:
            a = 1.0 - np.exp(-max(t - self._t, 1e-3) / self.time_constant)
            self._normal = _unit(self._normal + a * (normal - self._normal))
        self._t = t
        centre = points[[0, 5, 9, 13, 17]].mean(axis=0)
        return (points[list(TIPS)] - centre) @ self._normal * palmar_sign
