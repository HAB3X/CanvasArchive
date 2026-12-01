import os
from pathlib import Path

from canvasarchive import office_pdf


def fake_soffice(calls):
    """Stands in for LibreOffice: writes <stem>.pdf into --outdir, except for broken files."""
    def run(argv, **kwargs):
        calls.append(argv)
        src = Path(argv[-1])
        if "broken" not in src.name:
            out = Path(argv[argv.index("--outdir") + 1])
            (out / (src.stem + ".pdf")).write_bytes(b"%PDF-1.4 " + src.read_bytes())
    return run


def test_pdf_copies_sit_beside_the_original_and_follow_its_changes(tmp_path):
    files = tmp_path / "ABC-1" / "files" / "Week 1"
    files.mkdir(parents=True)
    (files / "Slides.pptx").write_bytes(b"slides")
    (files / "Slides.pdf").write_bytes(b"teacher's own pdf")       # never replaced
    (files / "Notes.docx").write_bytes(b"notes")
    (files / "broken.doc").write_bytes(b"?")
    (files / "data.csv").write_bytes(b"a,b")
    calls, logged = [], []
    assert office_pdf.make_copies(tmp_path, "soffice", run=fake_soffice(calls), log=logged.append) == 2
    assert (files / "Slides.pptx.pdf").read_bytes() == b"%PDF-1.4 slides"
    assert (files / "Notes.docx.pdf").is_file()
    assert (files / "Slides.pdf").read_bytes() == b"teacher's own pdf"
    assert logged == ["PDF copy of broken.doc not made"]
    assert calls[0][:5] == ["soffice", "--headless", "--norestore", "--convert-to", "pdf"]

    calls.clear()                                                   # nothing changed: only the broken one retried
    assert office_pdf.make_copies(tmp_path, "soffice", run=fake_soffice(calls)) == 0
    assert [Path(c[-1]).name for c in calls] == ["broken.doc"]

    (files / "Notes.docx").write_bytes(b"notes v2")                  # the original changed: remade
    old = (files / "Notes.docx.pdf").stat().st_mtime - 100
    os.utime(files / "Notes.docx.pdf", (old, old))
    assert office_pdf.make_copies(tmp_path, "soffice", run=fake_soffice([])) == 1
    assert (files / "Notes.docx.pdf").read_bytes() == b"%PDF-1.4 notes v2"


def test_finds_libreoffice_where_each_system_installs_it():
    assert office_pdf.find_soffice(which=lambda n: "/usr/bin/" + n) == "/usr/bin/soffice"
    mac = "/Applications/LibreOffice.app/Contents/MacOS/soffice"
    assert office_pdf.find_soffice(which=lambda n: None, exists=lambda p: p == mac, platform="darwin") == mac
    assert office_pdf.find_soffice(which=lambda n: None, exists=lambda p: False, platform="linux") is None
    win = office_pdf.find_soffice(which=lambda n: None, exists=lambda p: p.endswith("soffice.exe"), platform="win32")
    assert win and win.endswith(os.path.join("LibreOffice", "program", "soffice.exe"))


def test_real_libreoffice_makes_a_pdf_copy(tmp_path):
    """Runs where LibreOffice is installed (the CI office-pdf job)."""
    import subprocess
    import pytest
    soffice = office_pdf.find_soffice()
    if soffice is None:
        pytest.skip("LibreOffice isn't installed here")
    files = tmp_path / "ABC-1" / "files"
    files.mkdir(parents=True)
    (tmp_path / "notes.txt").write_text("Week 1 notes: supply and demand.", encoding="utf-8")
    subprocess.run([soffice, "--headless", "--convert-to", "docx", "--outdir", str(files),
                    str(tmp_path / "notes.txt")], check=True, capture_output=True, timeout=180)
    assert (files / "notes.docx").is_file()
    assert office_pdf.make_copies(tmp_path, soffice) == 1
    assert (files / "notes.docx.pdf").read_bytes().startswith(b"%PDF")
