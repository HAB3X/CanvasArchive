from canvasarchive.media import (
    CanvasMedia, DrmOrUnknown, ExternalLTI, ExternalToolCardBuilder, ExternalVendor, MediaDetector,
    YouTube, parse_timecode,
)

D = MediaDetector("lms.griffith.edu.au")


def first(html):
    return D.matches(html)[0]


def test_youtube_forms():
    for url in ["https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://youtu.be/dQw4w9WgXcQ",
                "https://www.youtube.com/embed/dQw4w9WgXcQ", "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ",
                "https://www.youtube.com/shorts/dQw4w9WgXcQ"]:
        m = first(f'<iframe src="{url}"></iframe>')
        assert m.classification == YouTube("dQw4w9WgXcQ", None)
        assert m.url == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"


def test_youtube_start_and_timecodes():
    m = first('<a href="https://youtu.be/dQw4w9WgXcQ?t=1h2m3s">x</a>')
    assert m.classification.start_seconds == 3723 and m.url.endswith("&t=3723")
    assert first('<a href="https://www.youtube.com/watch?v=dQw4w9WgXcQ&start=42">x</a>') \
        .classification.start_seconds == 42
    assert parse_timecode("90s") == 90 and parse_timecode("2m") == 120 and parse_timecode("x") is None


def test_non_youtube_link_ignored():
    assert D.matches('<a href="https://example.com/watch?v=abcdefgh">x</a>') == []
    assert D.matches('<a href="https://www.youtube.com/watch?v=short">x</a>') == []


def test_direct_instructuremedia_iframe():
    mid = "8f1b100a-4ea0-4137-965b-87ec05fd2163-24621"
    html = (f'<p><iframe class="lti-embed" title="Module 1-2" src="https://griffith-prod.instructuremedia.com/'
            f'lti/launch?custom_arc_media_id={mid}&amp;custom_arc_display_download=true&amp;'
            f'custom_arc_launch_type=bare_embed" width="720"></iframe></p>')
    m = first(html)
    assert m.classification == CanvasMedia(mid)
    assert m.download_permitted and m.canvas_file_id == 24621 and m.studio_media_id == mid
    assert html[m.start:m.end].startswith("<iframe") and html[m.start:m.end].endswith("</iframe>")


def test_bare_uuid_media_id_wrapped_in_retrieve():
    mid = "e6fac58f-7c04-4339-9aee-8e64959957f8"
    html = ('<iframe class="lti-embed" src="https://lms.griffith.edu.au/courses/30757/external_tools/'
            "retrieve?display=borderless&amp;url=https%3A%2F%2Fgriffith-prod.instructuremedia.com%2Flti%2F"
            f'launch%3Fcustom_arc_launch_type%3Dbare_embed%26custom_arc_media_id%3D{mid}"></iframe>')
    m = first(html)
    assert m.classification == CanvasMedia(mid)
    assert m.canvas_file_id is None and m.studio_media_id == mid and not m.download_permitted


def test_media_objects_and_data_media_id():
    m = first('<iframe src="https://lms.griffith.edu.au/media_objects_iframe/m-abc123"></iframe>')
    assert m.classification == CanvasMedia("m-abc123")
    assert first('<iframe data-media-id="m-9"></iframe>').classification == CanvasMedia("m-9")


def test_drm_and_vendors():
    assert isinstance(first('<iframe src="https://x/y.m3u8"></iframe>').classification, DrmOrUnknown)
    assert first('<iframe src="https://griffith.panopto.com.au/Pages/Embed.aspx?id=1"></iframe>') \
        .classification == ExternalLTI(ExternalVendor.PANOPTO)
    assert first('<iframe src="https://unknown.example/tool"></iframe>').classification \
        == ExternalLTI(ExternalVendor.GENERIC)


def test_video_element_only_flagged_when_unlocalizable():
    assert D.matches('<video src="https://cdn.example/lecture.mp4"></video>') == []
    m = first('<video><source src="https://x/stream.m3u8"></video>')
    assert isinstance(m.classification, DrmOrUnknown)


def test_card_contents():
    c = ExternalToolCardBuilder().card("Quiz\n1", ExternalVendor.GRADESCOPE,
                                       "https://www.gradescope.com/courses/1\r\n")
    assert "GRADESCOPE" in c.html_fragment and "Open in browser" in c.html_fragment
    assert c.url_contents == "[InternetShortcut]\r\nURL=https://www.gradescope.com/courses/1\r\n"
    assert "<string>https://www.gradescope.com/courses/1</string>" in c.webloc_contents
    assert c.planned_shortcut_relative_path == "media/shortcuts/Quiz1.webloc"
    none = ExternalToolCardBuilder("url").card("", ExternalVendor.ZOOM, "https://zoom.us/rec/1",
                                               include_shortcut=False, protected_content=True)
    assert none.planned_shortcut_relative_path is None
    assert "Zoom content" in none.html_fragment and "access control" in none.html_fragment


def test_page_chrome_frames_are_not_content():
    for src in ["about:blank", "https://sso.canvaslms.com/post_message_forwarding?rev=1",
                "/api/v1/canvadoc_session?blob=%7B%7D",
                "https://lms.griffith.edu.au/api/v1/canvadoc_session?blob=x", "javascript:void(0)"]:
        assert D.matches(f'<iframe src="{src}"></iframe>') == [], src
    # …but a genuine third-party embed still becomes a card
    assert len(D.matches('<iframe src="https://griffith.h5p.com/content/1/embed"></iframe>')) == 1


def test_echo360_launch_is_a_vendor_not_canvas_media():
    url = ("https://lms.griffith.edu.au/courses/16744/external_tools/retrieve?display=borderless&"
           "url=https%3A%2F%2Fecho360.net.au%2Flti%2F96a1be19-2f64-4ddd-9c5e-f413043195c1"
           "%3FmediaId%3D931b56d7-a32b-494a-bda6")
    m = first(f'<iframe class="lti-embed" src="{url}"></iframe>')
    assert m.classification == ExternalLTI(ExternalVendor.ECHO360)
    assert ExternalVendor.ECHO360.display_name == "Echo360" and ExternalVendor.ECHO360.badge == "ECHO360"
