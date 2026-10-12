from canvasarchive import link_header as lh

HEADER = (
    '<https://x.instructure.com/api/v1/courses?page=2&per_page=100>; rel="next", '
    '<https://x.instructure.com/api/v1/courses?page=1&per_page=100>; rel="first", '
    '<https://x.instructure.com/api/v1/courses?page=9&per_page=100>; rel="last"'
)


def test_basic_relations():
    m = lh.parse(HEADER)
    assert m["next"].endswith("page=2&per_page=100")
    assert m["first"].endswith("page=1&per_page=100")
    assert m["last"].endswith("page=9&per_page=100")


def test_comma_inside_url():
    m = lh.parse('<https://x/api?state[]=a,b&page=2>; rel="next"')
    assert m["next"] == "https://x/api?state[]=a,b&page=2"


def test_multi_value_rel_and_extra_params():
    links = lh.parse_links('<https://x/p2>; rel="next last"; title="Page \\"2\\""')
    assert links[0].relations == ["next", "last"]
    assert links[0].parameters["title"] == 'Page "2"'


def test_first_occurrence_wins():
    m = lh.parse('<https://x/a>; rel="next", <https://x/b>; rel="next"')
    assert m["next"] == "https://x/a"


def test_malformed_entry_does_not_swallow_the_rest():
    m = lh.parse('garbage, <https://x/ok>; rel="next"')
    assert m["next"] == "https://x/ok"


def test_relative_reference_resolved():
    assert lh.next_url('</api/v1/x?page=2>; rel="next"', base="https://c.edu/api/v1/x") \
        == "https://c.edu/api/v1/x?page=2"


def test_none_header():
    assert lh.next_url(None) is None
