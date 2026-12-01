import httpx

from canvasarchive import updates


def answer(status, body):
    return lambda: httpx.Response(status, json=body)


def test_a_newer_release_is_offered():
    info = updates.check("0.3.0", answer(200, {"tag_name": "v0.4.0", "html_url": "https://example/v0.4.0"}))
    assert info.state == "newer" and info.latest == "0.4.0" and info.url == "https://example/v0.4.0"
    assert "0.4.0 is available" in info.message


def test_up_to_date_and_older_tags():
    assert updates.check("0.3.0", answer(200, {"tag_name": "v0.3.0"})).state == "current"
    assert updates.check("0.10.0", answer(200, {"tag_name": "v0.9.9"})).state == "current"   # numbers, not text


def test_private_repo_offline_or_dev_build_is_unknown_never_an_error():
    assert updates.check("0.3.0", answer(404, {"message": "Not Found"})).state == "unknown"
    def offline():
        raise httpx.ConnectError("no network")
    unknown = updates.check("0.3.0", offline)
    assert unknown.state == "unknown" and unknown.url == updates.RELEASES_PAGE
    assert updates.check("dev", answer(200, {"tag_name": "v0.4.0"})).state == "unknown"
