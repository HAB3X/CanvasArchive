from pathlib import Path

from canvasarchive import transcribe
from canvasarchive.transcribe import Transcriber

VTT = "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\n Welcome to week one.\n"


def fake_tools(calls, speech=True):
    def run(argv, **kwargs):
        calls.append(argv[0])
        if argv[0] == "ffmpeg":
            Path(argv[-1]).write_bytes(b"RIFF")
        elif speech:
            Path(argv[argv.index("-of") + 1] + ".vtt").write_text(VTT, encoding="utf-8")
    return run


def test_a_lecture_without_captions_gets_them_once(tmp_path):
    video = tmp_path / "Week 1-abc.mp4"
    video.write_bytes(b"video")
    calls = []
    t = Transcriber("whisper-cli", "model.bin", "ffmpeg", "en", run=fake_tools(calls))
    made = t.caption(video)
    assert made == tmp_path / "Week 1-abc.en.vtt" and "Welcome to week one." in made.read_text(encoding="utf-8")
    assert calls == ["ffmpeg", "whisper-cli"]
    assert t.caption(video) is None and calls == ["ffmpeg", "whisper-cli"]   # done once


def test_existing_captions_or_no_speech_mean_no_new_file(tmp_path):
    video = tmp_path / "Week 2.mp4"
    video.write_bytes(b"video")
    (tmp_path / "Week 2.en.vtt").write_text(VTT, encoding="utf-8")
    calls = []
    assert Transcriber("w", "m", "ffmpeg", run=fake_tools(calls)).caption(video) is None and calls == []
    silent = tmp_path / "Silent.mp4"
    silent.write_bytes(b"video")
    assert Transcriber("w", "m", "ffmpeg", run=fake_tools([], speech=False)).caption(silent) is None
    assert transcribe.tried_marker(silent).exists()


def test_all_three_pieces_are_needed(tmp_path, monkeypatch):
    model = tmp_path / "ggml-base.en.bin"
    model.write_bytes(b"m")
    monkeypatch.setattr(transcribe.shutil, "which", lambda n: "/usr/bin/" + n)
    assert Transcriber.from_settings("", str(model)).whisper == "/usr/bin/whisper-cli"
    assert Transcriber.from_settings("", str(tmp_path / "missing.bin")) is None
    monkeypatch.setattr(transcribe.shutil, "which", lambda n: None)
    assert Transcriber.from_settings("/opt/whisper-cli", str(model)) is None      # no ffmpeg


def test_language_codes_are_cleaned():
    from canvasarchive.web import sanitize_language
    assert sanitize_language("EN") == "en" and sanitize_language("../x") == "x" and sanitize_language("") == "en"


def test_real_whisper_makes_captions(tmp_path):
    """Runs where whisper.cpp, a model and a spoken test video are given (the CI
    transcripts job): CANVASARCHIVE_WHISPER_MODEL and CANVASARCHIVE_SPEECH_VIDEO."""
    import os
    import shutil
    import pytest
    model, video = os.environ.get("CANVASARCHIVE_WHISPER_MODEL"), os.environ.get("CANVASARCHIVE_SPEECH_VIDEO")
    if not (model and video):
        pytest.skip("no whisper.cpp model or test video given")
    lecture = tmp_path / "Week 1-abc.mp4"
    shutil.copyfile(video, lecture)
    t = Transcriber.from_settings(os.environ.get("CANVASARCHIVE_WHISPER", ""), model)
    assert t is not None, "whisper.cpp, the model and ffmpeg should all be found"
    made = t.caption(lecture)
    assert made is not None
    text = made.read_text(encoding="utf-8").lower()
    assert "-->" in text and "supply and demand" in text
