import httpx

from canvasarchive import doctor
from canvasarchive.client import CanvasClient
from canvasarchive.config import Settings
from tests.fakecanvas import BASE, FakeCanvas


def run(tmp_path, monkeypatch, handler=None, creds=True):
    if creds:
        monkeypatch.setenv("CANVAS_BASE_URL", BASE)
        monkeypatch.setenv("CANVAS_TOKEN", "T")
    else:
        monkeypatch.delenv("CANVAS_BASE_URL", raising=False)
        monkeypatch.delenv("CANVAS_TOKEN", raising=False)
        monkeypatch.setattr("canvasarchive.credentials._keyring",
                            lambda: (_ for _ in ()).throw(ImportError("no keyring")))
    handler = handler or FakeCanvas().handler
    factory = lambda b, t: CanvasClient(b, lambda: t, transport=httpx.MockTransport(handler))  # noqa: E731
    return {c.name: c for c in doctor.run_checks(Settings(archive_dir=str(tmp_path / "a")), factory)}


def test_everything_healthy(tmp_path, monkeypatch):
    c = run(tmp_path, monkeypatch)
    assert c["Canvas accepts your token"].status == "ok" and "Me" in c["Canvas accepts your token"].detail
    assert c["Canvas URL and token"].status == "ok"
    assert c["Archive folder"].status in ("ok", "warn")


def test_rejected_token_says_how_to_fix_it(tmp_path, monkeypatch):
    c = run(tmp_path, monkeypatch, handler=lambda r: httpx.Response(401))
    chk = c["Canvas accepts your token"]
    assert chk.status == "fail" and "New Access Token" in chk.fix


def test_wrong_address_and_offline_are_distinguished(tmp_path, monkeypatch):
    c = run(tmp_path, monkeypatch, handler=lambda r: httpx.Response(404))
    assert "does not look like a Canvas" in c["Canvas accepts your token"].detail

    def boom(req):
        raise httpx.ConnectError("no route")

    c = run(tmp_path, monkeypatch, handler=boom)
    assert "Could not reach Canvas" in c["Canvas accepts your token"].detail


def test_missing_credentials(tmp_path, monkeypatch):
    c = run(tmp_path, monkeypatch, creds=False)
    assert c["Canvas URL and token"].status == "fail" and "canvasarchive login" in c["Canvas URL and token"].fix
    assert "Canvas accepts your token" not in c


def test_format():
    text = doctor.format_checks([doctor.Check("A", "ok", "fine"),
                                 doctor.Check("B", "fail", "broken", "do this")])
    assert "✔ A: fine" in text and "✘ B: broken" in text and "→ do this" in text
