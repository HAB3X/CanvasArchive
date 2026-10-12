import hashlib

from canvasarchive.sanitize import (
    MAX_COMPONENT_BYTES, sanitize_component, sanitize_path, unique_name,
)


def test_reserved_punctuation_replaced():
    assert sanitize_component('a/b\\c:d?e*f|g"h<i>j') == "a_b_c_d_e_f_g_h_i_j"


def test_whitespace_folded_and_controls_dropped():
    assert sanitize_component("a\tb\u00a0c\x00d\x7fe") == "a b cde"
    assert sanitize_component("  many   spaces  ") == "many spaces"


def test_leading_trailing_dots_and_empty():
    assert sanitize_component("..hidden.") == "hidden"
    assert sanitize_component("...") == "untitled"
    assert sanitize_component("") == "untitled"


def test_windows_device_names():
    assert sanitize_component("CON") == "CON_"
    assert sanitize_component("nul.txt") == "nul_.txt"
    assert sanitize_component("COM3") == "COM3_"
    assert sanitize_component("console") == "console"


def test_nfc_normalisation():
    assert sanitize_component("e\u0301") == "\u00e9"


def test_idempotent():
    for raw in ["a/b", "CON", "x" * 400 + ".pdf", "  ..a.. ", "😀" * 100]:
        once = sanitize_component(raw)
        assert sanitize_component(once) == once


def test_truncation_keeps_extension_and_hash():
    raw = "n" * 400 + ".pdf"
    out = sanitize_component(raw)
    assert len(out.encode()) <= MAX_COMPONENT_BYTES
    assert out.endswith(".pdf")
    assert "-" + hashlib.sha256(raw.encode()).hexdigest()[:8] + ".pdf" in out


def test_truncation_never_splits_a_character():
    out = sanitize_component("é" * 300)
    out.encode("utf-8")  # would raise on a split surrogate
    assert len(out.encode()) <= MAX_COMPONENT_BYTES


def test_truncation_does_not_split_zwj_emoji():
    family = "\U0001F468\u200D\U0001F469\u200D\U0001F467"  # 18 bytes
    out = sanitize_component(family * 30)
    body = out.split("-")[0]
    assert body == family * (len(body) // len(family))


def test_sanitize_path_drops_traversal_and_normalises_separators():
    assert sanitize_path("../Lectures\\Week 3/./notes.pdf") == "Lectures/Week 3/notes.pdf"
    assert sanitize_path("/abs/path") == "abs/path"
    assert sanitize_path("..") == ""


def test_unique_name_is_case_insensitive():
    assert unique_name("Notes.pdf", {"notes.PDF"}) == "Notes (2).pdf"
    assert unique_name("Notes.pdf", {"notes.pdf", "Notes (2).pdf"}) == "Notes (3).pdf"
    assert unique_name("fresh.txt", {"other"}) == "fresh.txt"
