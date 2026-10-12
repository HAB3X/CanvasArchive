"""Grade maths — port of Grades/GradeEngine.swift and Grades/WhatIfEngine.swift."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Optional

from .store import Store


@dataclass
class ScoredItem:
    points_possible: Optional[float]
    score: Optional[float]            # None == not yet graded
    excused: bool = False
    id: Optional[int] = None

    @property
    def is_graded(self) -> bool:
        return (not self.excused) and self.score is not None and (self.points_possible or 0) > 0


@dataclass
class WeightedGroup:
    weight_percent: float
    items: list[ScoredItem] = field(default_factory=list)

    @property
    def percent(self) -> Optional[float]:
        graded = [i for i in self.items if i.is_graded]
        if not graded:
            return None
        possible = sum(i.points_possible or 0 for i in graded)
        if possible <= 0:
            return None
        return sum(i.score or 0 for i in graded) / possible * 100


def simple_percentage(items: list[ScoredItem]) -> Optional[float]:
    graded = [i for i in items if i.is_graded]
    if not graded:
        return None
    possible = sum(i.points_possible or 0 for i in graded)
    return sum(i.score or 0 for i in graded) / possible * 100 if possible > 0 else None


def weighted_course_percentage(groups: list[WeightedGroup]) -> Optional[float]:
    """Canvas' own algorithm: ungraded groups drop out and the remaining weights
    renormalise; with no weights at all it is a plain points ratio."""
    if sum(g.weight_percent for g in groups) <= 0:
        return simple_percentage([i for g in groups for i in g.items])
    graded = [(g.weight_percent, g.percent) for g in groups if g.percent is not None]
    if not graded:
        return None
    total = sum(w for w, _ in graded)
    if total <= 0:
        return None
    return sum(w * p for w, p in graded) / total


# ---------------------------------------------------------------------------
# country scales
# ---------------------------------------------------------------------------
COUNTRIES = ("australia", "unitedStates", "unitedKingdom", "canada", "newZealand")
GPA_MAX = {"australia": 7.0, "unitedStates": 4.0, "unitedKingdom": None, "canada": 4.33,
           "newZealand": 9.0}
DISPLAY = {"australia": "Australia (GPA 7.0 / WAM)", "unitedStates": "United States (GPA 4.0)",
           "unitedKingdom": "United Kingdom (Honours)", "canada": "Canada (GPA 4.33)",
           "newZealand": "New Zealand (GPA 9.0)"}

_BANDS: dict[str, list[tuple[float, str, Optional[float]]]] = {
    "australia": [(85, "HD", 7.0), (75, "D", 6.0), (65, "C", 5.0), (50, "P", 4.0), (0, "F", 0.0)],
    "unitedStates": [(90, "A", 4.0), (87, "A-", 3.7), (83, "B+", 3.3), (80, "B", 3.0),
                     (77, "B-", 2.7), (73, "C+", 2.3), (70, "C", 2.0), (67, "C-", 1.7),
                     (63, "D+", 1.3), (60, "D", 1.0), (0, "F", 0.0)],
    "unitedKingdom": [(70, "First Class", None), (60, "2:1", None), (50, "2:2", None),
                      (40, "Third Class", None), (0, "Fail", None)],
    "canada": [(90, "A+", 4.33), (85, "A", 4.0), (80, "A-", 3.7), (77, "B+", 3.3), (73, "B", 3.0),
               (70, "B-", 2.7), (67, "C+", 2.3), (63, "C", 2.0), (60, "C-", 1.7), (57, "D+", 1.3),
               (53, "D", 1.0), (50, "D-", 0.7), (0, "F", 0.0)],
    "newZealand": [(90, "A+", 9.0), (85, "A", 8.0), (80, "A-", 7.0), (75, "B+", 6.0), (70, "B", 5.0),
                   (65, "B-", 4.0), (60, "C+", 3.0), (55, "C", 2.0), (50, "C-", 1.0),
                   (0, "D/E", 0.0)],
}


def band(percent: float, country: str) -> tuple[float, str, Optional[float]]:
    bands = sorted(_BANDS[country], key=lambda b: b[0], reverse=True)
    return next((b for b in bands if percent >= b[0]), bands[-1])


def label(percent: float, country: str) -> str:
    return band(percent, country)[1]


def gpa_points(percent: float, country: str) -> Optional[float]:
    return band(percent, country)[2]


# ---------------------------------------------------------------------------
# degree roll-up + what-if
# ---------------------------------------------------------------------------
@dataclass
class CourseMark:
    course_id: int
    percent: Optional[float]
    is_dropped: bool = False
    is_failed: bool = False
    is_excluded_by_user: bool = False

    @property
    def included(self) -> bool:
        return self.percent is not None and not self.is_dropped and not self.is_excluded_by_user


def wam(courses: list[CourseMark]) -> Optional[float]:
    inc = [c for c in courses if c.included]
    return sum(c.percent or 0 for c in inc) / len(inc) if inc else None


def cumulative_gpa(courses: list[CourseMark], country: str) -> Optional[float]:
    if GPA_MAX[country] is None:
        return None
    pts = [gpa_points(c.percent, country) for c in courses if c.included]
    pts = [p for p in pts if p is not None]
    return sum(pts) / len(pts) if pts else None


@dataclass
class RequiredScore:
    required_points: float
    required_percent_of_item: float
    is_achievable: bool


def required_score(groups: list[WeightedGroup], group_index: int, item_index: int,
                   target_percent: float) -> Optional[RequiredScore]:
    """Score needed on one ungraded item to reach `target_percent` overall."""
    if not (0 <= group_index < len(groups)) or not (0 <= item_index < len(groups[group_index].items)):
        return None
    target_group = groups[group_index]
    n = target_group.items[item_index].points_possible
    if not n or n <= 0:
        return None
    other_weight = other_fixed = 0.0
    for i, g in enumerate(groups):
        if i == group_index:
            continue
        p = g.percent
        if p is None:
            continue
        other_weight += g.weight_percent
        other_fixed += g.weight_percent * p
    w = target_group.weight_percent
    if w <= 0:
        return None
    earned = possible = 0.0
    for i, it in enumerate(target_group.items):
        if i != item_index and it.is_graded:
            earned += it.score or 0
            possible += it.points_possible or 0
    total_weight = other_weight + w
    if total_weight <= 0:
        return None
    required_group_percent = (target_percent * total_weight - other_fixed) / w
    required_earned = required_group_percent / 100 * (possible + n)
    pts = required_earned - earned
    return RequiredScore(pts, pts / n * 100, 0 <= pts <= n)


def project_wam(courses: list[CourseMark], hypothetical_count: int,
                hypothetical_percent: float) -> dict:
    inc = [c for c in courses if c.included]
    n, s = len(inc), sum(c.percent or 0 for c in inc)
    new_n = n + hypothetical_count
    projected = (s + hypothetical_count * hypothetical_percent) / new_n if new_n > 0 \
        else hypothetical_percent
    return {"current_wam": s / n if n else None, "projected_wam": projected,
            "courses_considered": n, "hypothetical_courses": hypothetical_count,
            "hypothetical_grade_percent": hypothetical_percent}


def courses_needed(courses: list[CourseMark], target_wam: float,
                   hypothetical_percent: float) -> Optional[int]:
    inc = [c for c in courses if c.included]
    n, s = len(inc), sum(c.percent or 0 for c in inc)
    if n > 0 and s / n >= target_wam:
        return 0
    if hypothetical_percent <= target_wam:
        return None
    k = (target_wam * n - s) / (hypothetical_percent - target_wam)
    if not math.isfinite(k) or k <= 0:
        return None
    return math.ceil(k)


# ---------------------------------------------------------------------------
# from the archive
# ---------------------------------------------------------------------------
def course_groups(store: Store, course_id: int) -> list[tuple[str, WeightedGroup, list[dict]]]:
    """Assignment groups for a course as (name, WeightedGroup, assignment rows)."""
    settings = store.record(course_id, "courseSettings", "course")
    weighted = bool(settings["extra"].get("apply_weights")) if settings else True
    groups = {r["canvas_id"]: r for r in store.records(course_id, "assignmentGroup")}
    buckets: dict[Optional[int], list[dict]] = {}
    for a in store.records(course_id, "assignment", include_orphans=False):
        buckets.setdefault(a["extra"].get("group_id"), []).append(a)
    out = []
    for gid, rows in buckets.items():
        g = groups.get(gid)
        items = []
        for a in rows:
            if a["extra"].get("omit_from_final_grade"):
                continue                  # "Do not count this assignment towards the final grade"
            sub = a["extra"].get("submission") or {}
            score = sub.get("score")
            items.append(ScoredItem(a["extra"].get("points"),
                                    float(score) if score is not None else None,
                                    bool(sub.get("excused")), a.get("canvas_id")))
        out.append((g["title"] if g else "Assignments",
                    WeightedGroup(float(g["extra"].get("weight") or 0) if (g and weighted) else 0.0,
                                  items), rows))
    return sorted(out, key=lambda t: (groups.get(next(iter(
        [k for k, v in groups.items() if v["title"] == t[0]]), None), {}).get("position") or 0, t[0]))


def course_percentage(store: Store, course_id: int) -> Optional[float]:
    return weighted_course_percentage([g for _, g, _ in course_groups(store, course_id)])
