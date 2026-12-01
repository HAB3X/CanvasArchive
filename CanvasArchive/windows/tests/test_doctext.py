import zipfile

from canvasarchive import doctext


def word(path, *paragraphs):
    body = "".join(f'<w:p><w:r><w:t xml:space="preserve">{t}</w:t></w:r></w:p>' for t in paragraphs)
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("word/document.xml", f'<w:document><w:body>{body}</w:body></w:document>')
    return path


def slides(path, *texts):
    with zipfile.ZipFile(path, "w") as z:
        for i, t in enumerate(texts, start=1):
            z.writestr(f"ppt/slides/slide{i}.xml", f"<p:sld><a:t>{t}</a:t><a:t>(slide {i})</a:t></p:sld>")
    return path


def pdf(path, text):
    """A one-page PDF with `text`, written by hand (no PDF library needed to make it)."""
    stream = f"BT /F1 12 Tf 72 720 Td ({text}) Tj ET".encode()
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>",
               b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
               b"/Resources << /Font << /F1 5 0 R >> >> >>",
               b"<< /Length " + str(len(stream)).encode() + b" >>\nstream\n" + stream + b"\nendstream",
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    out, offsets = bytearray(b"%PDF-1.4\n"), []
    for n, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out += f"{n} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    out += b"".join(f"{o:010d} 00000 n \n".encode() for o in offsets)
    out += f"trailer << /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    path.write_bytes(bytes(out))
    return path


def test_word_paragraphs(tmp_path):
    f = word(tmp_path / "Reading.docx", "Heteroskedasticity &amp; you", "Week 3")
    assert doctext.extract(f) == "Heteroskedasticity & you\nWeek 3"


def test_slides_in_order(tmp_path):
    f = slides(tmp_path / "Lecture.pptx", *(f"Topic {i}" for i in range(1, 12)))
    text = doctext.extract(f)
    assert text.index("Topic 2 ") < text.index("Topic 10 ")   # slide 10 after slide 2, not before
    assert "Topic 11 (slide 11)" in text


def test_pdf_text(tmp_path):
    assert "Opportunity cost" in doctext.extract(pdf(tmp_path / "Notes.pdf", "Opportunity cost"))


def test_damaged_or_other_files_give_no_text(tmp_path):
    bad = tmp_path / "broken.docx"
    bad.write_bytes(b"not a zip")
    assert doctext.extract(bad) == ""
    other = tmp_path / "photo.png"
    other.write_bytes(b"\x89PNG")
    assert doctext.extract(other) == "" and not doctext.can_read(other)
