from canvasarchive.pace import PaceMeter


def test_time_left_follows_the_recent_pace():
    now = [0.0]
    m = PaceMeter(clock=lambda: now[0])
    m.record(0, 100)
    assert m.label() == ""                       # one sample: nothing to say
    now[0] = 10
    m.record(10, 100)
    assert m.seconds_left() == 90 and m.label() == "about 2 min left"
    m.record(10, 40)                             # a new phase: start again
    assert m.seconds_left() is None
    now[0] = 40
    m.record(10, 40)
    now[0] = 45
    m.record(10, 40)                             # stalled: no estimate
    assert m.label() == ""


def test_wording():
    now = [0.0]
    m = PaceMeter(clock=lambda: now[0])
    m.record(0, 1000)
    now[0] = 5
    m.record(500, 1000)
    assert m.label() == "less than a minute left"
    now[0] = 20
    m.record(500, 1000)
    now[0] = 30
    m.record(501, 1000)                          # 1 item in 10 s: 499 left
    assert m.label() == "about 1.4 h left"
