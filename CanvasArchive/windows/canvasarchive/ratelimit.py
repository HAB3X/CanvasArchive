"""Canvas rate-limit handling — port of Networking/RateLimiter.swift."""

from __future__ import annotations

import random
import threading
import time
from dataclasses import dataclass
from email.utils import parsedate_to_datetime
from typing import Callable, Mapping


@dataclass
class RateLimitConfig:
    full_bucket: float = 700
    low_remaining: float = 150
    critical_remaining: float = 50
    max_proactive_delay: float = 10
    base_delay: float = 1
    max_backoff: float = 120
    jitter_fraction: float = 0.3


def parse_retry_after(raw: str, now: float | None = None) -> float | None:
    raw = raw.strip()
    if not raw:
        return None
    try:
        seconds = float(raw)
        return seconds if seconds > 0 else None
    except ValueError:
        pass
    try:
        when = parsedate_to_datetime(raw).timestamp()
    except (TypeError, ValueError):
        return None
    delta = when - (time.time() if now is None else now)
    return delta if delta > 0 else None


def is_rate_limit_response(status: int, headers: Mapping[str, str], body: bytes | None) -> bool:
    if status == 429:
        return True
    remaining = headers.get("x-rate-limit-remaining")
    if remaining is not None:
        try:
            if float(remaining.strip()) <= 0:
                return True
        except ValueError:
            pass
    if status == 403 and body:
        return b"rate limit exceeded" in body.lower()
    return False


class RateLimiter:
    def __init__(
        self,
        config: RateLimitConfig | None = None,
        now: Callable[[], float] = time.monotonic,
        jitter: Callable[[], float] = random.random,
        sleeper: Callable[[float], None] = time.sleep,
    ) -> None:
        self.config = config or RateLimitConfig()
        self._now, self._jitter, self._sleep = now, jitter, sleeper
        self.remaining: float | None = None
        self.escalation = 0
        self._penalty_until: float | None = None
        self._lock = threading.Lock()      # one limiter is shared by every worker thread

    def will_send(self) -> None:
        cfg = self.config
        with self._lock:            # decide under the lock, sleep outside it
            delay = 0.0
            if self._penalty_until is not None:
                until, self._penalty_until = self._penalty_until, None
                delay = min(max(0.0, until - self._now()), cfg.max_backoff)
            elif self.remaining is not None:
                if self.remaining <= cfg.critical_remaining:
                    delay = cfg.max_proactive_delay
                elif self.remaining < cfg.low_remaining:
                    span = max(1.0, cfg.low_remaining - cfg.critical_remaining)
                    fraction = max(0.0, min(1.0, (cfg.low_remaining - self.remaining) / span))
                    delay = fraction * cfg.max_proactive_delay
                    if delay <= 0.001:
                        delay = 0.0
        if delay > 0:
            self._sleep(delay)

    def observe(self, status: int, headers: Mapping[str, str], body: bytes | None = None) -> None:
        with self._lock:
            self._observe(status, headers, body)

    def _observe(self, status: int, headers: Mapping[str, str], body: bytes | None) -> None:
        h = {k.lower(): v for k, v in headers.items()}
        raw = h.get("x-rate-limit-remaining")
        if raw is not None:
            try:
                self.remaining = min(float(raw.strip()), self.config.full_bucket * 2)
            except ValueError:
                pass

        throttled = status == 429 or (status == 403 and is_rate_limit_response(status, h, body))
        if throttled:
            self.escalation += 1
            retry = parse_retry_after(h["retry-after"]) if "retry-after" in h else None
            base = retry if retry is not None else self._backoff(self.escalation)
            if retry is None:
                base += base * self.config.jitter_fraction * self._clamped_jitter()
            self._arm(base)
        elif 200 <= status < 300:
            self.escalation = 0

    def register_retryable_failure(self, attempt: int, retry_after: float | None = None) -> None:
        with self._lock:
            self._register(attempt, retry_after)

    def _register(self, attempt: int, retry_after: float | None) -> None:
        self.escalation = max(self.escalation, attempt)
        base = retry_after if retry_after is not None else self._backoff(attempt)
        if retry_after is None:
            base += base * self.config.jitter_fraction * self._clamped_jitter()
        self._arm(base)

    def _arm(self, seconds: float) -> None:
        until = self._now() + min(max(0.0, seconds), self.config.max_backoff)
        self._penalty_until = max(self._penalty_until, until) if self._penalty_until else until

    def _backoff(self, attempt: int) -> float:
        raw = self.config.base_delay * (2 ** max(0, attempt - 1))
        return min(raw, self.config.max_backoff)

    def _clamped_jitter(self) -> float:
        return max(0.0, min(1.0, self._jitter()))
