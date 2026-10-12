"""A tiny in-memory Canvas for end-to-end sync tests (httpx.MockTransport)."""

from __future__ import annotations

import json
from urllib.parse import urlsplit

import httpx

HOST = "lms.example.edu"
BASE = f"https://{HOST}"


class FakeCanvas:
    def __init__(self, base: str = BASE) -> None:
        self.base = base
        self.host = urlsplit(base).hostname
        self.requests: list[httpx.Request] = []
        self.pages = {
            "intro": {"url": "intro", "page_id": 1, "title": "Intro", "updated_at": "2026-08-01T00:00:00Z",
                      "body": ('<p>Welcome. See <a href="/courses/7/assignments/50">A1</a>, '
                               '<a href="/courses/7/modules/items/900">the module item</a> and the '
                               '<a href="/courses/7/files/70/download?verifier=x">slides</a>.</p>'
                               '<img src="/courses/7/files/71/preview"><p>\\(x^2\\)</p>')},
            "week-1": {"url": "week-1", "page_id": 2, "title": "Week 1", "updated_at": "2026-08-02T00:00:00Z",
                       "body": "<p>Reading list for week one.</p>"},
        }
        self.assignments = [{
            "id": "50", "name": "Assignment 1: Essay", "description": "<p>Write an essay on markets.</p>",
            "updated_at": "2026-08-03T00:00:00Z", "due_at": "2026-09-01T00:00:00Z",
            "points_possible": 40, "submission_types": ["online_upload"],
            "html_url": f"{self.base}/courses/7/assignments/50", "assignment_group_id": "5",
            "submission": {
                "workflow_state": "graded", "score": 33, "grade": "33", "attempt": 2,
                "submitted_at": "2026-08-30T10:00:00Z",
                "attachments": [{"id": "80", "display_name": "essay.docx",
                                 "url": f"{self.base}/files/80/download"}],
                "submission_history": [
                    {"attempt": 1, "score": 20, "submitted_at": "2026-08-20T10:00:00Z",
                     "attachments": [{"id": "81", "display_name": "essay-draft.docx",
                                      "url": f"{self.base}/files/81/download"}]},
                    {"attempt": 2, "score": 33, "submitted_at": "2026-08-30T10:00:00Z",
                     "attachments": [{"id": "80", "display_name": "essay.docx",
                                      "url": f"{self.base}/files/80/download"}]}],
                "submission_comments": [
                    {"author_name": "Prof X", "comment": "Good argument.\nWatch the citations.",
                     "created_at": "2026-09-02T09:00:00Z",
                     "attachments": [{"id": "82", "display_name": "marked-up.pdf",
                                      "url": f"{self.base}/files/82/download"}]},
                    {"author_name": "Prof X", "comment": "", "created_at": "2026-09-02T09:05:00Z",
                     "media_comment": {"url": f"{self.base}/media_comments/mc1",
                                       "media_type": "video", "content-type": "video/mp4",
                                       "media_id": "m_abc", "display_name": "Feedback"}}]},
            "rubric": [{"id": "r1", "description": "Clarity", "points": 10}],
        }]
        self.files = [
            {"id": "70", "display_name": "Slides.pdf", "filename": "slides.pdf", "folder_id": "20",
             "content-type": "application/pdf", "size": 11, "updated_at": "2026-08-01T00:00:00Z",
             "md5": "m70", "url": f"{self.base}/files/70/download"},
            {"id": "71", "display_name": "diagram.png", "filename": "diagram.png", "folder_id": "20",
             "content-type": "image/png", "size": 4, "updated_at": "2026-08-01T00:00:00Z",
             "md5": "m71", "url": f"{self.base}/files/71/download"},
        ]
        self.file_bytes = {"70": b"%PDF-slides", "71": b"\x89PNG", "80": b"DOCX", "90": b"RULES",
                           "91": b"REPLYFILE", "81": b"DRAFT", "82": b"MARKEDUP"}
        self.topics = [{"id": "30", "title": "Introduce yourself", "message": "<p>Say hi</p>",
                        "updated_at": "2026-08-04T00:00:00Z", "posted_at": "2026-08-04T00:00:00Z",
                        "user_name": "Prof X", "is_announcement": False,
                        "attachments": [{"id": "90", "display_name": "rules.pdf",
                                         "url": f"{self.base}/files/90/download?verifier=abc"}]}]
        self.quizzes = [{"id": "60", "title": "Midterm quiz", "description": "<p>Closed book.</p>",
                         "quiz_type": "assignment", "points_possible": 20, "question_count": 2,
                         "due_at": "2026-09-10T00:00:00Z", "time_limit": 30, "allowed_attempts": 2,
                         "html_url": f"{self.base}/courses/7/quizzes/60"}]
        self.quiz_submissions = {"60": [{"id": "600", "attempt": 1, "score": 15, "kept_score": 15,
                                         "finished_at": "2026-09-09T10:00:00Z",
                                         "workflow_state": "complete"}]}
        self.quiz_questions = {"60": [
            {"id": "1", "question_name": "Q1", "question_text": "<p>What is GDP?</p>", "points_possible": 10,
             "question_type": "multiple_choice_question",
             "answers": [{"text": "Output", "weight": 100}, {"text": "Prices", "weight": 0}]},
            {"id": "2", "question_name": "Q2", "question_text": "<p>Define inflation.</p>",
             "points_possible": 10, "question_type": "essay_question", "answers": []}]}
        self.quiz_questions_open = True
        self.file_bytes_extra = {"90": b"RULES", "91": b"REPLYFILE"}
        self.media = {"/media_comments/mc1": b"VIDEOFEEDBACK"}
        self.announcements = [{"id": "31", "title": "Welcome!", "message": "<p>Term starts Monday</p>",
                               "updated_at": "2026-08-05T00:00:00Z", "posted_at": "2026-08-05T00:00:00Z",
                               "user_name": "Prof X", "is_announcement": True}]
        self.modules = [{"id": "10", "name": "Week 1", "position": 1, "state": "started"}]
        self.items = [
            {"id": "900", "title": "Intro page", "type": "Page", "page_url": "intro", "position": 1},
            {"id": "901", "title": "A1", "type": "Assignment", "content_id": "50", "position": 2},
            {"id": "902", "title": "Slides", "type": "File", "content_id": "70", "position": 3},
            {"id": "904", "title": "Midterm", "type": "Quiz", "content_id": "60", "position": 5},
            {"id": "903", "title": "Gradescope quiz", "type": "ExternalTool",
             "external_url": "https://www.gradescope.com/courses/1", "position": 4},
        ]

    # ------------------------------------------------------------------
    def handler(self, req: httpx.Request) -> httpx.Response:
        self.requests.append(req)
        u = urlsplit(str(req.url))
        path = u.path
        if u.hostname != self.host:
            return httpx.Response(404)
        if path in self.media:
            return httpx.Response(200, content=self.media[path])
        if path.startswith("/files/") and path.endswith("/download"):
            fid = path.split("/")[2]
            return httpx.Response(200, content=self.file_bytes.get(fid, b""))
        if not path.startswith("/api/v1/"):
            return httpx.Response(404)
        p = path[len("/api/v1/"):]
        j = lambda data: httpx.Response(200, json=data)  # noqa: E731

        if p == "courses":
            return j([{"id": "7", "name": "Intro to Economics", "course_code": "ECON101"}])
        if p == "courses/7":
            return j({"id": "7", "name": "Intro to Economics", "course_code": "ECON101",
                      "term": {"name": "T1 2026"}, "updated_at": "2026-08-06T00:00:00Z",
                      "syllabus_body": "<h1>Syllabus</h1><p>Be nice.</p>"})
        if p == "courses/7/tabs":
            return j([{"id": "home", "label": "Home", "position": 1}])
        if p == "courses/7/modules":
            return j(self.modules)
        if p == "courses/7/modules/10/items":
            return j(self.items)
        if p == "courses/7/pages":
            return j([{k: v for k, v in pg.items() if k != "body"} for pg in self.pages.values()])
        if p.startswith("courses/7/pages/"):
            pg = self.pages.get(p.rsplit("/", 1)[1])
            return j(pg) if pg else httpx.Response(404)
        if p == "courses/7/assignments":
            return j(self.assignments)
        if p == "courses/7/assignment_groups":
            return j([{"id": "5", "name": "Essays", "group_weight": 40, "position": 1}])
        if p == "courses/7/discussion_topics":
            if "only_announcements" in str(req.url):
                return j(self.announcements)
            return j(self.topics)
        if p == "courses/7/discussion_topics/30/view":
            return j({"view": [{"id": "1", "user_name": "Sam", "message": "<p>Hi all!</p>",
                                "created_at": "2026-08-04T01:00:00Z",
                                "attachment": {"id": "91", "display_name": "my notes.txt",
                                               "url": f"{BASE}/files/91/download?verifier=def"},
                                "replies": [{"id": "2", "user_name": "Prof X",
                                             "message": "<p>Welcome Sam</p>",
                                             "created_at": "2026-08-04T02:00:00Z"}]}]})
        if p == "courses/7/quizzes":
            return j(self.quizzes)
        if p.startswith("courses/7/quizzes/") and p.endswith("/submissions"):
            return j({"quiz_submissions": self.quiz_submissions.get(p.split("/")[3], [])})
        if p.startswith("courses/7/quizzes/") and p.endswith("/questions"):
            if not self.quiz_questions_open:
                return httpx.Response(401, json={"errors": [{"message": "unauthorized"}]})
            return j(self.quiz_questions.get(p.split("/")[3], []))
        if p == "courses/7/folders":
            return j([{"id": "20", "name": "Readings", "full_name": "course files/Readings"}])
        if p == "courses/7/files":
            return j(self.files)
        return httpx.Response(404, json={"errors": [{"message": "not found"}]})
