from canvasarchive.store import Store


def test_new_counts_what_a_sync_brought_after_the_course_was_opened(tmp_path):
    store = Store(tmp_path / "archive.sqlite")
    try:
        opened = "2026-11-30T10:00:00Z"
        rows = [("page", "a", "updated", "2026-11-30T11:00:00Z"),          # new since opened
                ("assignment", "b", "updated", "2026-11-30T09:00:00Z"),    # seen already
                ("announcement", "c", "fresh", "2026-11-30T11:00:00Z"),    # unchanged
                ("file", "d", "updated", "2026-11-30T11:00:00Z")]          # files aren't counted
        for kind, key, state, at in rows:
            store.upsert_record(7, kind, key, state=state, last_fetched_at=at)
        assert store.new_counts({"7": opened}) == {7: 1}
        assert store.new_counts({}) == {}
    finally:
        store.close()


def test_opening_a_course_restarts_its_badge(tmp_path, monkeypatch):
    from canvasarchive import web
    monkeypatch.setattr(web, "save_settings", lambda s: None)
    app = web.App.__new__(web.App)
    app.settings = web.Settings(archive_dir=str(tmp_path))
    assert app.mark_viewed("7") == {"ok": True}
    assert app.settings.course_viewed["7"].endswith("Z")
    assert "error" in app.mark_viewed("seven")
