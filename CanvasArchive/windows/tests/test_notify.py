from canvasarchive import notify


def test_each_system_has_its_own_notification_command():
    argv, env = notify.command("Canvas archive updated", "3 new items", platform="win32")
    assert argv[0] == "powershell" and "ToastNotificationManager" in argv[-1]
    # The text travels in the environment, never inside the script.
    assert env == {"CANVASARCHIVE_TITLE": "Canvas archive updated", "CANVASARCHIVE_BODY": "3 new items"}
    assert "3 new items" not in argv[-1]
    argv, env = notify.command("T", "B", platform="darwin")
    assert argv[0] == "osascript" and argv[-2:] == ["T", "B"] and env == {}
    argv, _ = notify.command("T", "B", platform="linux", which=lambda name: "/usr/bin/" + name)
    assert argv == ["notify-send", "--app-name=CanvasArchive", "T", "B"]
    assert notify.command("T", "B", platform="linux", which=lambda name: None) is None


def test_the_summary_says_what_changed():
    assert notify.summary(3, 2, 0) == "3 new items, 2 updated"
    assert notify.summary(1, 0, 1) == "1 new item, 1 couldn't be saved"
    assert notify.summary(0, 0, 0) is None


def test_a_scheduled_sync_that_cannot_start_says_why(monkeypatch):
    from canvasarchive import cli, credentials
    sent = []
    monkeypatch.setattr(cli.notify, "send", lambda title, body: sent.append((title, body)))
    def no_sign_in(*a, **k):
        raise credentials.CredentialsUnavailable("not signed in")
    monkeypatch.setattr(cli, "build_services", no_sign_in)
    assert cli.main(["sync", "--notify"]) == 2
    assert sent == [("CanvasArchive sync stopped", "not signed in")]
    sent.clear()
    assert cli.main(["sync"]) == 2 and sent == []
