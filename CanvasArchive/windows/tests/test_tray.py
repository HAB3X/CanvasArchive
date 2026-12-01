from canvasarchive import tray


def test_the_tray_says_what_is_happening():
    assert tray.status_text({"running": False}) == "CanvasArchive"
    assert tray.status_text({"running": True, "done": 45, "total": 100, "left": "about 3 min left"}) \
        == "Syncing… 45% · about 3 min left"
    assert tray.status_text({"running": True, "done": 0, "total": 0}) == "Syncing…"
    assert tray.status_text({"running": True, "review": {"courses": []}}) == "Waiting for you to check the sync"
    assert tray.status_text({"running": False}, paused=2) == "Paused: 2 courses to resume"


def test_tray_actions_drive_the_app():
    class Job:
        running = False
        def snapshot(self):
            return {"running": self.running}

    class App:
        def __init__(self):
            self.job, self.started = Job(), []
            self.settings = type("S", (), {"paused_courses": [4]})()
        def start_sync(self, ids):
            self.started.append(ids)

    app, shown = App(), []
    actions = tray.TrayActions(app, show_window=lambda: shown.append(1), quit_app=lambda: None)
    assert actions.status() == "Paused: 1 course to resume" and actions.can_sync()
    actions.sync_now()
    assert app.started == [None]
    app.job.running = True
    assert not actions.can_sync()


def test_the_tray_icon_ships_with_the_app():
    assert tray.ICON.is_file()
