from canvasarchive.asset_hosts import file_extension, is_downloadable_asset_host as ok


def test_hosts():
    assert ok("instructure-uploads.s3.amazonaws.com")
    assert ok("du11hjcvx0uqb.cloudfront.net")
    assert ok("cluster200.canvas-user-content.com")
    assert ok("x.inscloudgate.net")
    assert ok("inst-fs-iad-prod.inscloud.net")
    assert ok("griffith-prod.instructuremedia.com")
    assert not ok("example.com")
    assert not ok("randombucket.s3.amazonaws.com")
    assert not ok(None) and not ok("")


def test_extension():
    assert file_extension("application/pdf; charset=binary", None) == "pdf"
    assert file_extension(None, "https://x/y/photo.JPG?x=1") == "jpg"
    assert file_extension("application/octet-stream", "https://x/y/file.tar") == "tar"
    assert file_extension(None, "https://x/y/noext") is None
    assert file_extension(None, "https://x/y/toolongext.abcdefg") is None
