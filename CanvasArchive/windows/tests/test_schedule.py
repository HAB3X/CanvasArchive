from pathlib import Path

import pytest

from canvasarchive import cli, schedule

CMD = ["/usr/bin/python3", "-m", "canvasarchive", "sync", "--archive", "/data/My Archive"]


def test_windows_uses_task_scheduler():
    p = schedule.plan_install("win32", "06:05", [r"C:\Program Files\CA\CanvasArchive.exe", "sync"])
    assert p.files == {}
    c = p.commands[0]
    assert c[:2] == ["schtasks", "/Create"] and "/SC" in c and "DAILY" in c and "06:05" in c
    assert '"C:\\Program Files\\CA\\CanvasArchive.exe" sync' in c   # quoted path with a space


def test_macos_writes_a_launchd_agent(tmp_path):
    p = schedule.plan_install("darwin", "23:59", CMD, home=tmp_path)
    plist = tmp_path / "Library/LaunchAgents/app.canvasarchive.sync.plist"
    body = p.files[str(plist)]
    assert "<key>Hour</key><integer>23</integer>" in body and "<integer>59</integer>" in body
    assert "<string>/data/My Archive</string>" in body and "<string>sync</string>" in body
    assert ["launchctl", "load", str(plist)] in p.commands


def test_linux_systemd_timer_and_cron_fallback(tmp_path):
    p = schedule.plan_install("linux", "07:30", CMD, home=tmp_path, has_systemd=True)
    svc = p.files[str(tmp_path / ".config/systemd/user/canvasarchive.service")]
    timer = p.files[str(tmp_path / ".config/systemd/user/canvasarchive.timer")]
    assert "ExecStart=/usr/bin/python3 -m canvasarchive sync --archive '/data/My Archive'" in svc
    assert "OnCalendar=*-*-* 07:30:00" in timer and "Persistent=true" in timer
    assert ["systemctl", "--user", "enable", "--now", "canvasarchive.timer"] in p.commands
    c = schedule.plan_install("linux", "07:30", CMD, home=tmp_path, has_systemd=False)
    assert c.commands[0][0] == "__cron_add__" and c.commands[0][1].startswith("30 7 * * * ")


def test_bad_time_is_rejected_and_remove_plans(tmp_path):
    for bad in ("25:00", "7", "ab:cd", "12:60"):
        with pytest.raises(ValueError):
            schedule.plan_install("linux", bad, CMD)
    r = schedule.plan_remove("darwin", home=tmp_path)
    assert list(r.files.values()) == [""] and r.commands[0][0] == "launchctl"
    assert schedule.plan_remove("win32").commands[0][:2] == ["schtasks", "/Delete"]


def test_apply_dry_run_touches_nothing_and_real_apply_writes_files(tmp_path):
    p = schedule.plan_install("linux", "07:30", CMD, home=tmp_path, has_systemd=True)
    log = schedule.apply(p, dry_run=True)
    assert any(l.startswith("write ") for l in log) and not (tmp_path / ".config").exists()
    p.commands.clear()                                  # don't run systemctl in a test
    schedule.apply(p)
    assert (tmp_path / ".config/systemd/user/canvasarchive.timer").is_file()
    r = schedule.plan_remove("linux", home=tmp_path, has_systemd=True)
    r.commands.clear()
    schedule.apply(r)
    assert not (tmp_path / ".config/systemd/user/canvasarchive.timer").exists()


def test_cli_dry_run(capsys):
    assert cli.main(["schedule", "install", "--at", "08:15", "--dry-run"]) == 0
    out = capsys.readouterr().out
    assert "08:15" in out or "8" in out and "Scheduled" in out
    assert cli.main(["schedule", "install", "--at", "99:99", "--dry-run"]) == 2
