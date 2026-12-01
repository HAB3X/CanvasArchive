import httpx

from canvasarchive.client import CanvasClient
from canvasarchive.layout import ArchiveLayout
from canvasarchive.pipeline import (
    AssetPipeline, MediaPreferences, course_context, keep_embed, normalized_text_data,
)
from canvasarchive.ratelimit import RateLimiter
from canvasarchive.references import FileNameHint, ImageStrategy, Kind
from canvasarchive.video import DisabledVideoLocalizer

BASE = "https://lms.example.edu"


def make(tmp_path, handler=lambda r: httpx.Response(404), video=None):
    layout = ArchiveLayout(tmp_path / "arc")
    layout.ensure_directories()
    client = CanvasClient(BASE, lambda: "TOKEN", transport=httpx.MockTransport(handler),
                          rate_limiter=RateLimiter(sleeper=lambda s: None))
    return AssetPipeline(client, layout, video or DisabledVideoLocalizer()), layout


def test_course_context_depths(tmp_path):
    root = tmp_path / "arc"
    cd = root / "courses" / "X-1"
    assert course_context(root, cd / "pages").depth_within_course == 1
    assert course_context(root, cd / "pages").depth_from_archive_root == 3
    assert course_context(root, cd).depth_within_course == 0
    assert course_context(root, cd / "pages").course_dir == cd.resolve()
    assert course_context(root, tmp_path / "elsewhere").depth_from_archive_root == 1


def test_localize_repoints_files_and_images_relative_to_html_dir(tmp_path):
    pipe, layout = make(tmp_path)
    course = layout.course_dir("X", 9)
    html = ('<p><a href="/courses/9/files/5/download?verifier=v">Slides</a>'
            '<img src="/files/6/preview"><a href="/courses/9/pages/intro">Intro</a>'
            '<a href="https://example.com/x">ext</a></p>')
    idx = {5: FileNameHint("Slides.pdf", "course files/Week 1")}
    r = pipe.localize(html, 9, course / "pages", file_index=idx)
    assert 'href="../files/Week%201/Slides.pdf"' in r.html
    assert 'src="../files/by-id/6"' in r.html
    assert 'href="../pages/intro.html"' in r.html
    assert 'href="https://example.com/x"' in r.html
    kinds = {ref.canvas_file_id: ref.kind for ref in r.asset_refs if ref.canvas_file_id}
    assert kinds == {5: Kind.FILE, 6: Kind.IMAGE}
    assert '<meta charset="utf-8">' in r.html


def test_youtube_kept_with_fallback_link(tmp_path):
    pipe, layout = make(tmp_path)
    html = '<iframe src="https://www.youtube.com/embed/dQw4w9WgXcQ"></iframe>'
    r = pipe.localize(html, 1, layout.course_dir("X", 1) / "pages")
    assert 'loading="lazy"' in r.html and "Watch on YouTube" in r.html
    assert r.media_outcomes[0].kind == "keptRemoteEmbed"


def test_external_tool_becomes_card_and_shortcuts_are_written(tmp_path):
    pipe, layout = make(tmp_path)
    course = layout.course_dir("X", 1)
    html = '<iframe title="Quiz 1" src="https://www.gradescope.com/courses/1/assignments/2"></iframe>'
    r = pipe.localize(html, 1, course / "pages")
    assert "canvas-archive-card" in r.html and "<iframe" not in r.html
    assert (course / "media/shortcuts/Quiz 1.webloc").is_file()
    assert (course / "media/shortcuts/Quiz 1.url").read_bytes().startswith(b"[InternetShortcut]\r\n")
    assert r.media_outcomes[0].kind == "placeholderCard"


MID = "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621"
STUDIO_EMBED = (f'<iframe class="lti-embed" title="Lecture 1" src="https://studio.instructuremedia.com/lti/'
                f'launch?custom_arc_media_id={MID}&amp;custom_arc_display_download=true"></iframe>')
SRT = "1\r\n00:00:01,000 --> 00:00:02,500\r\nHello class\r\n"


STUDIO_FORM = ('<form action="https://studio.instructuremedia.com/lti/launch" method="POST">'
               '<input type="hidden" name="oauth_signature" value="a+b/c=">'
               f'<input type="hidden" name="custom_arc_media_id" value="{MID}"></form>')


def studio_handler(calls, sessionless_refused=False):
    """Canvas + Studio + CDN, answering the way griffith-prod.instructuremedia.com
    did live (2026-10-28/29). `sessionless_refused`: Canvas refuses the one-time
    launch to a cookie sign-in, as BrkBuilds/Canvas-Downloader measured at its
    school, and only the tool page a browser opens carries the launch form."""
    def handler(req):
        calls.append(req)
        u = req.url
        if u.path == "/api/v1/courses/1/external_tools/sessionless_launch" and sessionless_refused:
            return httpx.Response(401, json={"status": "unauthorized",
                                             "errors": [{"message": "user not authorized to perform that action"}]})
        if u.path == "/courses/1/external_tools/retrieve":
            assert u.params["url"].startswith("https://studio.instructuremedia.com/lti/launch?custom_arc_media_id=")
            return httpx.Response(200, html=f"<html><body>{STUDIO_FORM}<iframe name='tool_content'></iframe></body></html>")
        if u.path == "/api/v1/courses/1/external_tools/sessionless_launch":
            assert u.params["url"].startswith("https://studio.instructuremedia.com/lti/launch?custom_arc_media_id=")
            return httpx.Response(200, json={"url": f"{BASE}/courses/1/external_tools/sessionless_launch?verifier=v"})
        if u.host == "lms.example.edu" and u.path == "/courses/1/external_tools/sessionless_launch":
            assert "authorization" not in req.headers
            return httpx.Response(200, text=STUDIO_FORM)
        if req.method == "POST" and u.path == "/lti/launch":
            assert req.content == f"oauth_signature=a%2Bb%2Fc%3D&custom_arc_media_id={MID}".encode()
            return httpx.Response(302, headers={"Location": f"https://studio.instructuremedia.com/lti-app/bare-embed/{MID}?lti_params=P1"})
        if u.path.startswith("/lti-app/"):
            return httpx.Response(200, text="<html></html>")
        if u.path == "/api/lti/launch_params":
            return httpx.Response(200, json={"session": {"user": {"id": 7}, "token": "T"}})
        if u.path == "/api/media_management/caption_files/g-1":   # needs no credential
            assert "authorization" not in req.headers
            return httpx.Response(200, text=SRT)
        if u.host == "studio.instructuremedia.com" and u.path.startswith("/api/"):
            assert req.headers["authorization"] == 'Bearer user_id="7", token="T"'
            assert req.headers["x-lti-params"] == "P1"
            if u.path == f"/api/media_management/media/{MID}/lti_perspective":
                return httpx.Response(200, json={"perspective_id": "p-9"})
            if u.path == "/api/media_management/perspectives/p-9":
                return httpx.Response(200, json={"perspective": {"media": {"id": "24621", "title": "Lecture 1", "sources": [
                    {"download_url": "https://cdn.example.com/hi.mp4", "mime_type": "video/mp4", "metadata": {"height": 1080}},
                    {"download_url": "https://cdn.example.com/lo.mp4", "mime_type": "video/mp4", "metadata": {"height": 720}},
                    {"download_url": "https://cdn.example.com/a.m4a", "mime_type": "audio/mp4", "metadata": {"height": 0}}]}}})
            if u.path == "/api/media_management/media/24621/caption_files":
                return httpx.Response(200, json={"caption_files": [
                    {"url": "/api/media_management/caption_files/g-1", "srclang": "en", "label": "English",
                     "subtitle_format": "srt", "status": "generated", "is_empty": "0"},
                    {"url": "/api/media_management/caption_files/g-2", "srclang": "fr", "label": "French",
                     "subtitle_format": "srt", "status": "processing", "is_empty": "0"}]})
        if u.host == "cdn.example.com":
            assert "authorization" not in req.headers
            return httpx.Response(200, content=b"VIDEO" if "lo.mp4" in u.path else b"BIG")
        return httpx.Response(404)
    return handler


def test_studio_embed_downloads_best_rendition_and_captions(tmp_path):
    calls = []
    pipe, layout = make(tmp_path, studio_handler(calls))
    course = layout.course_dir("X", 1)
    r = pipe.localize(STUDIO_EMBED, 1, course / "pages")
    videos = sorted((course / "media/video").glob("Lecture 1-*.mp4"))
    assert len(videos) == 1 and videos[0].read_bytes() == b"VIDEO"
    name = videos[0].stem
    assert (course / f"media/video/{name}.en.vtt").read_text() == "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.500\nHello class\n"
    assert not (course / f"media/video/{name}.fr.vtt").exists()           # still processing
    assert f'src="../media/video/{name}.mp4"' in r.html
    assert f'<track kind="captions" srclang="en" label="en" src="../media/video/{name.replace(" ", "%20")}.en.vtt">' in r.html
    assert r.media_outcomes[0].kind == "localizedVideo"

    # A re-sync reuses the saved video and captions without asking Studio again.
    calls.clear()
    again = pipe.localize(STUDIO_EMBED, 1, course / "pages")
    assert calls == [] and again.html == r.html


def test_studio_failure_falls_back_to_card_with_reason(tmp_path):
    pipe, layout = make(tmp_path)   # every endpoint 404s
    html = ('<iframe src="https://x.instructuremedia.com/lti/launch?'
            'custom_arc_media_id=e6fac58f-7c04-4339-9aee-8e64959957f8"></iframe>')
    r = pipe.localize(html, 1, layout.course_dir("X", 1) / "pages")
    assert "canvas-archive-card" in r.html and "wouldn't open Canvas Studio" in r.html


def test_studio_disabled_by_policy(tmp_path):
    pipe, layout = make(tmp_path)
    html = ('<iframe src="https://x.instructuremedia.com/lti/launch?'
            'custom_arc_media_id=aaaaaaaa-0000-0000-0000-000000000000-5"></iframe>')
    r = pipe.localize(html, 1, layout.course_dir("X", 1) / "pages",
                      media=MediaPreferences(canvas_studio="embedOnly"))
    assert "turned off" in r.html


def test_math_is_injected_with_depth(tmp_path):
    pipe, layout = make(tmp_path)
    r = pipe.localize(r"<p>\(x^2\)</p>", 1, layout.course_dir("X", 1) / "pages")
    assert 'href="../../../vendor/katex/katex.min.css"' in r.html
    assert any(a.kind == Kind.STYLESHEET for a in r.asset_refs)


def test_mojibake_repaired_during_localize(tmp_path):
    pipe, layout = make(tmp_path)
    mangled = "“Hello” — café".encode("utf-8").decode("latin-1")
    r = pipe.localize(f"<p>{mangled}</p>", 1, layout.course_dir("X", 1) / "pages")
    assert "“Hello”" in r.html


def test_fetch_assets_dedupes_and_strips_auth_for_remote(tmp_path):
    seen = []

    def handler(req):
        seen.append(req)
        if req.url.host == "lms.example.edu" and "/files/5/download" in req.url.path:
            return httpx.Response(200, content=b"PDFDATA")
        if req.url.host == "cdn.example.com":
            return httpx.Response(200, content=b"IMG", headers={"content-type": "image/png"})
        return httpx.Response(404)

    pipe, layout = make(tmp_path, handler)
    course = layout.course_dir("X", 1)
    html = ('<a href="/files/5/download">a</a><a href="/courses/1/files/5">b</a>'
            '<img src="https://cdn.example.com/p.png">')
    r = pipe.localize(html, 1, course / "pages")
    results = pipe.fetch_assets(r.asset_refs, course)
    assert (course / "files/by-id/5").read_bytes() == b"PDFDATA"
    assert (course / r.asset_refs[-1].planned_relative_path).read_bytes() == b"IMG"
    cdn = [q for q in seen if q.url.host == "cdn.example.com"]
    assert cdn and "authorization" not in cdn[0].headers
    file_calls = [q for q in seen if "/files/5/download" in q.url.path]
    assert len(file_calls) == 1               # two links, one download
    assert len(results) == 3


def test_fetch_failure_is_captured_not_raised(tmp_path):
    pipe, layout = make(tmp_path)
    course = layout.course_dir("X", 1)
    r = pipe.localize('<a href="/files/9/download">a</a>', 1, course / "pages")
    results = pipe.fetch_assets(r.asset_refs, course)
    assert isinstance(next(iter(results.values())), Exception)


def test_text_normalisation():
    assert normalized_text_data(b"\xef\xbb\xbfWEBVTT", "vtt", None) == b"WEBVTT"
    assert normalized_text_data("caf\xe9".encode("latin-1"), "srt", None) == "caf\xe9".encode()
    assert normalized_text_data(b"\x89PNG\xff", "png", "image/png") == b"\x89PNG\xff"


def test_keep_embed_is_lazy_once():
    out = keep_embed('<iframe src="x"></iframe>', "https://y", "Watch")
    assert out.count('loading="lazy"') == 1
    assert keep_embed(out.split("\n")[0], "https://y", "Watch").count('loading="lazy"') == 1


def test_studio_opens_through_the_tool_page_when_the_one_time_launch_is_refused(tmp_path):
    calls = []
    pipe, layout = make(tmp_path, studio_handler(calls, sessionless_refused=True))
    course = layout.course_dir("X", 1)
    r = pipe.localize(STUDIO_EMBED, 1, course / "pages")
    videos = sorted((course / "media/video").glob("Lecture 1-*.mp4"))
    assert len(videos) == 1 and videos[0].read_bytes() == b"VIDEO", r.media_outcomes
    assert any(c.url.path == "/courses/1/external_tools/retrieve" for c in calls)


def test_an_audio_only_copy_of_a_lecture_when_asked_for(tmp_path):
    from canvasarchive.pipeline import MediaPreferences
    calls = []
    pipe, layout = make(tmp_path, studio_handler(calls))
    course = layout.course_dir("X", 1)
    r = pipe.localize(STUDIO_EMBED, 1, course / "pages", MediaPreferences(lecture_audio=True))
    video = next((course / "media/video").glob("Lecture 1-*.mp4"))
    audio = video.with_suffix(".m4a")
    assert audio.read_bytes() == b"BIG"                       # Studio's own audio rendition
    assert f'href="../media/video/{audio.name.replace(" ", "%20")}"' in r.html

    # Turned on later: a video saved earlier gets its audio copy on the next sync.
    audio.unlink()
    calls.clear()
    pipe.localize(STUDIO_EMBED, 1, course / "pages", MediaPreferences(lecture_audio=True))
    assert audio.is_file()
    # Off (the default): no audio copy, and nothing asked of Studio for one.
    audio.unlink()
    calls.clear()
    pipe.localize(STUDIO_EMBED, 1, course / "pages")
    assert not audio.exists() and calls == []


def test_a_video_recorded_in_the_canvas_editor_keeps_its_captions(tmp_path):
    """Teachers record short videos straight into a page (a Canvas upload, not
    Studio). Its caption tracks come from the Media Tracks API."""
    def handler(req):
        u = req.url
        if u.path == "/api/v1/files/555":
            return httpx.Response(200, json={"id": 555, "content-type": "video/mp4",
                                             "url": "https://cdn.example.com/v.mp4"})
        if u.path == "/api/v1/media_attachments/555/media_tracks":
            assert u.params.get("include[]") == "content"
            return httpx.Response(200, json=[
                {"locale": "en", "kind": "subtitles", "content": "1\n00:00:01,000 --> 00:00:02,000\nWelcome\n"},
                {"locale": "fr", "kind": "subtitles", "content": "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nBienvenue\n"}])
        if u.host == "cdn.example.com":
            return httpx.Response(200, content=b"VIDEO")
        return httpx.Response(404)

    pipe, layout = make(tmp_path, handler)
    course = layout.course_dir("X", 1)
    html = f'<iframe src="{BASE}/media_attachments_iframe/555?type=video" title="Week 1 intro"></iframe>'
    r = pipe.localize(html, 1, course / "pages")
    video = course / "media/video/Week 1 intro.mp4"
    assert video.read_bytes() == b"VIDEO", r.media_outcomes
    assert (course / "media/video/Week 1 intro.en.vtt").read_text() == "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.000\nWelcome\n"
    assert "Bienvenue" in (course / "media/video/Week 1 intro.fr.vtt").read_text()
    assert 'srclang="en"' in r.html and 'srclang="fr"' in r.html
