from canvasarchive.ratelimit import RateLimiter, is_rate_limit_response, parse_retry_after


def make():
    clock = {"t": 1000.0}
    slept: list[float] = []
    rl = RateLimiter(now=lambda: clock["t"], jitter=lambda: 0.0, sleeper=slept.append)
    return rl, clock, slept


def test_no_delay_when_bucket_is_healthy():
    rl, _, slept = make()
    rl.observe(200, {"X-Rate-Limit-Remaining": "600"})
    rl.will_send()
    assert slept == []


def test_proactive_delay_scales_then_caps():
    rl, _, slept = make()
    rl.observe(200, {"X-Rate-Limit-Remaining": "100"})   # halfway between 150 and 50
    rl.will_send()
    assert slept == [5.0]
    rl.observe(200, {"X-Rate-Limit-Remaining": "10"})
    rl.will_send()
    assert slept[-1] == 10


def test_429_honours_retry_after_and_clamps():
    rl, _, slept = make()
    rl.observe(429, {"Retry-After": "7"})
    rl.will_send()
    assert slept == [7.0]
    rl.observe(429, {"Retry-After": "86400"})
    rl.will_send()
    assert slept[-1] == 120


def test_exponential_backoff_escalates_and_resets_on_success():
    rl, _, slept = make()
    for expected in (1.0, 2.0, 4.0):
        rl.observe(429, {})
        rl.will_send()
        assert slept[-1] == expected
    rl.observe(200, {})
    rl.observe(429, {})
    rl.will_send()
    assert slept[-1] == 1.0


def test_403_only_throttles_with_marker():
    assert is_rate_limit_response(403, {}, b"403 Forbidden (Rate Limit Exceeded)")
    assert not is_rate_limit_response(403, {}, b"user not authorized")
    assert is_rate_limit_response(200, {"x-rate-limit-remaining": "0"}, None)


def test_parse_retry_after():
    assert parse_retry_after("12") == 12
    assert parse_retry_after("0") is None
    assert parse_retry_after("soon") is None
    assert parse_retry_after("Wed, 21 Oct 2015 07:28:10 GMT", now=1445412490 - 10) == 10
