from canvasarchive import studio_sources as ss


def test_media_sources_object_string_and_int_heights():
    s = ss.parse("""{"media_sources":[
      {"url":"https://cdn.example/a.mp4","content_type":"video/mp4","height":"360"},
      {"url":"https://cdn.example/b.mp4","content_type":"video/mp4","height":720}]}""")
    assert [x.height for x in s] == [360, 720]


def test_bare_array_and_wrapper():
    assert len(ss.parse('[{"url":"https://x/y.mp4","content_type":"video/mp4","height":480}]')) == 1
    assert len(ss.parse('{"media_object":{"media_sources":[{"url":"https://x/y.mp4","height":480}]}}')) == 1


def test_file_objects():
    assert len(ss.parse('{"id":1,"content-type":"video/mp4","url":"https://x/f.mp4"}')) == 1
    assert ss.parse('{"id":1,"content-type":"application/pdf","url":"https://x/f.pdf"}') == []


def test_skips_audio_and_non_http():
    s = ss.parse("""{"media_sources":[
      {"url":"https://x/a.m4a","content_type":"audio/mp4"},
      {"url":"ftp://x/b.mp4","content_type":"video/mp4"},
      {"url":"https://x/c.mp4","content_type":"video/mp4","height":240}]}""")
    assert [x.height for x in s] == [240]


def test_garbage():
    assert ss.parse("not json") == []
    assert ss.parse("{}") == []


def test_choose():
    a, b, c = (ss.StudioMediaSource(f"https://x/{h}", h) for h in (360, 720, 1080))
    assert ss.choose([a, b, c], 720).height == 720
    assert ss.choose([b, c], 480).height == 720
    assert ss.choose([], 720) is None
