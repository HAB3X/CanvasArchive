from canvasarchive import content_hasher as ch


def test_signed_url_and_host_do_not_change_hash():
    a = '<a href="https://x.instructure.com/files/9/download?verifier=AAA&wrap=1">f</a>'
    b = '<a href="/files/9/download">f</a>'
    assert ch.hash_html(a) == ch.hash_html(b)


def test_rce_attributes_and_whitespace_ignored():
    a = '<p>hi  there</p>\r\n\r\n\r\n<a data-api-endpoint="https://x/api" data-api-returntype="File" href="/f">f</a>  '
    b = '<p>hi there</p>\n\n<a href="/f">f</a>'
    assert ch.hash_html(a) == ch.hash_html(b)


def test_real_content_change_changes_hash():
    assert ch.hash_html("<p>one</p>") != ch.hash_html("<p>two</p>")


def test_signature_separator_prevents_collisions_and_none_is_empty():
    assert ch.signature(["ab", "c"]) != ch.signature(["a", "bc"])
    assert ch.signature([None, "x"]) == ch.signature(["", "x"])


def test_json_hash_is_key_order_and_number_form_independent():
    assert ch.hash_json('{"b":1,"a":[1,2]}') == ch.hash_json('{"a":[1,2],"b":1.0}')
    assert ch.hash_json('{"a":true}') != ch.hash_json('{"a":1}')
    assert ch.hash_json("not json") == ch.hash_json("{{")


def test_json_strings_are_url_scrubbed():
    a = '{"u":"https://x.instructure.com/files/1/download?verifier=Z"}'
    b = '{"u":"/files/1/download"}'
    assert ch.hash_json(a) == ch.hash_json(b)
