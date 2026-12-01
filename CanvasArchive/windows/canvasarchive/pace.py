"""Time left for the progress bar, from the last few seconds of progress
(the Mac app's ThroughputMeter does the same for its sync bar)."""

from __future__ import annotations

import time
from collections import deque
from typing import Callable, Optional

WINDOW = 15.0          # seconds of history used
MINIMUM_SPAN = 3.0     # less than this gives no estimate rather than a wild one


class PaceMeter:
    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self._clock = clock
        self._samples: deque[tuple[float, int]] = deque()
        self._total = 0

    def record(self, done: int, total: int) -> None:
        if total != self._total:        # a new phase counts something else: start again
            self._samples.clear()
            self._total = total
        now = self._clock()
        self._samples.append((now, done))
        while self._samples and now - self._samples[0][0] > WINDOW:
            self._samples.popleft()

    def seconds_left(self) -> Optional[float]:
        if len(self._samples) < 2 or self._total <= 0:
            return None
        (t0, d0), (t1, d1) = self._samples[0], self._samples[-1]
        if t1 - t0 < MINIMUM_SPAN or d1 <= d0:
            return None
        return max(0.0, (self._total - d1) * (t1 - t0) / (d1 - d0))

    def label(self) -> str:
        left = self.seconds_left()
        if left is None:
            return ""
        if left < 60:
            return "less than a minute left"
        minutes = round(left / 60)
        return f"about {minutes} min left" if minutes < 60 else f"about {minutes / 60:.1f} h left"
