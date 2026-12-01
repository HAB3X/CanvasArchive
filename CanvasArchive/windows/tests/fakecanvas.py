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
        self.signed_out = False   # Canvas refuses the sign-in (an expired session)
        self.grading_standards: list = []   # most schools hide these from students
        self.sign_out_after: int | None = None   # ...from this many API requests on
        self.api_requests = 0
        self.pages = {
            "intro": {"url": "intro", "page_id": 1, "title": "Intro", "updated_at": "2026-08-01T00:00:00Z",
                      "body": ('<p>Welcome. See <a href="/courses/7/assignments/50">A1</a>, '
                               '<a href="/courses/7/modules/items/900">the module item</a> and the '
                               '<a href="/courses/7/files/70/download?verifier=x">slides</a>.</p>'
                               '<img src="/courses/7/files/71/preview"><p>\\(x^2\\)</p>')},
            "week-1": {"url": "week-1", "page_id": 2, "title": "Week 1", "updated_at": "2026-08-02T00:00:00Z",
                       "body": "<p>Reading list for week one.</p>"},
        }
        self.new_quizzes: dict = {}   # assignment id -> what /api/quiz/v1 answers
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
                           "91": b"REPLYFILE", "81": b"DRAFT", "82": b"MARKEDUP",
                           "95": b"GROUPPLAN", "96": b"OUTLINE", "97": b"APPROVAL", "98": b"CV"}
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
        if path.startswith("/api/"):
            self.api_requests += 1
            if self.sign_out_after is not None and self.api_requests > self.sign_out_after:
                self.signed_out = True
        if self.signed_out and path.startswith("/api/"):
            # What Canvas answers once a browser session has expired.
            return httpx.Response(401, json={"status": "unauthenticated",
                                             "errors": [{"message": "user authorization required"}]})
        if path in self.media:
            return httpx.Response(200, content=self.media[path])
        if path.startswith("/files/") and path.endswith("/download"):
            fid = path.split("/")[2]
            return httpx.Response(200, content=self.file_bytes.get(fid, b""))
        if path.startswith("/api/quiz/v1/courses/7/quizzes/"):
            # The New Quizzes service: shares a quiz with students, or refuses.
            quiz = self.new_quizzes.get(path.rsplit("/", 1)[1])
            return httpx.Response(200, json=quiz) if quiz else httpx.Response(401, json={"message": "unauthorized"})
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
        if p.startswith("courses/7/pages/") and p.count("/") == 3:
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
        if p == "courses/7/grading_standards":
            return j(self.grading_standards)
        if p == "courses/7/quizzes":
            return j(self.quizzes)
        if p.startswith("courses/7/quizzes/") and p.endswith("/submissions"):
            return j({"quiz_submissions": self.quiz_submissions.get(p.split("/")[3], [])})
        if p.startswith("courses/7/quizzes/") and p.endswith("/questions"):
            if not self.quiz_questions_open:
                return httpx.Response(401, json={"errors": [{"message": "unauthorized"}]})
            return j(self.quiz_questions.get(p.split("/")[3], []))
        if p == "users/self":
            return j({"id": "1000", "name": "Me"})
        if p == "courses/7/enrollments":
            return j([{"type": "StudentEnrollment", "grades": {
                "current_score": 81.2, "final_score": 40.1, "current_grade": "D", "final_grade": "F"}}])
        if p == "courses/7/users":
            return j([{"id": "5", "name": "Prof Xavier", "short_name": "Xavier", "email": "x@school.edu",
                       "enrollments": [{"type": "TeacherEnrollment"}]},
                      {"id": "6", "name": "Tia Tutor", "enrollments": [{"type": "TaEnrollment"}]}])
        if p == "courses/7/sections":
            return j([{"id": "70", "name": "Tutorial 3", "start_at": "2026-07-20T00:00:00Z"}])
        if p == "calendar_events":
            if "user_1000" in str(req.url):
                return j([{"id": "401", "title": "Dentist", "start_at": "2026-09-06T03:00:00Z",
                           "end_at": "2026-09-06T04:00:00Z"}])
            return j([{"id": "400", "title": "Midterm review session", "start_at": "2026-09-05T01:00:00Z",
                       "end_at": "2026-09-05T02:00:00Z", "location_name": "Room N44",
                       "description": "<p>Bring questions</p>", "html_url": f"{self.base}/calendar?e=400"}])
        if p == "users/self/groups":
            return j([{"id": "300", "name": "Project Team", "course_id": "7", "members_count": 4,
                       "description": "<p>Group project</p>"},
                      {"id": "301", "name": "Other course group", "course_id": "99"}])
        if p == "groups/300/files":
            return j([{"id": "95", "display_name": "plan.docx", "filename": "plan.docx", "folder_id": "310",
                       "size": 4, "updated_at": "2026-09-01T00:00:00Z", "md5": "g95",
                       "url": f"{self.base}/files/95/download"}])
        if p == "groups/300/folders":
            return j([{"id": "310", "name": "Drafts", "full_name": "files/Drafts"}])
        if p == "groups/300/pages":
            return j([{"url": "kickoff", "title": "Kickoff", "updated_at": "2026-09-01T00:00:00Z"}])
        if p == "groups/300/pages/kickoff":
            return j({"url": "kickoff", "title": "Kickoff", "body": "<p>Team plan: ship it.</p>"})
        if p == "groups/300/discussion_topics":
            return j([{"id": "320", "title": "Who does what?", "message": "<p>Assign roles</p>",
                       "updated_at": "2026-09-02T00:00:00Z", "user_name": "Sam"}])
        if p == "groups/300/discussion_topics/320/view":
            return j({"view": [{"id": "321", "user_name": "Tia", "message": "<p>I take slides</p>",
                                "created_at": "2026-09-02T01:00:00Z",
                                "attachment": {"id": "96", "display_name": "outline.txt",
                                               "url": f"{self.base}/files/96/download"}}]})
        if p == "conversations":
            scope = req.url.params.get("scope")
            if scope == "inbox":
                return j([{"id": "500", "subject": "Extension request", "message_count": 2,
                           "last_message_at": "2026-09-03T00:00:00Z", "workflow_state": "read"}])
            return j([])
        if p == "conversations/500":
            return j({"id": "500", "subject": "Extension request",
                      "participants": [{"id": "1000", "name": "Me"}, {"id": "5", "name": "Prof Xavier"}],
                      "messages": [
                          {"id": "1", "author_id": "1000", "created_at": "2026-09-02T00:00:00Z",
                           "body": "Hi,\ncan I have two more days?"},
                          {"id": "2", "author_id": "5", "created_at": "2026-09-03T00:00:00Z",
                           "body": "Yes, granted.",
                           "attachments": [{"id": "97", "display_name": "approval.pdf",
                                            "url": f"{self.base}/files/97/download"}]}]})
        if p == "planner_notes":
            return j([{"id": "700", "title": "Start essay", "details": "Outline first",
                       "todo_date": "2026-08-25T00:00:00Z", "course_id": "7"}])
        if p == "users/self/folders":
            return j([{"id": "800", "name": "Personal", "full_name": "my files/Personal"}])
        if p == "users/self/files":
            return j([{"id": "98", "display_name": "cv.pdf", "filename": "cv.pdf", "folder_id": "800",
                       "size": 3, "updated_at": "2026-05-01T00:00:00Z", "md5": "m98",
                       "url": f"{self.base}/files/98/download"}])
        if p == "courses/7/outcome_results":
            return j({"outcome_results": [{"id": "9", "score": 3, "possible": 4, "percent": 0.75,
                                           "mastery": True, "links": {"learning_outcome": "88"},
                                           "submitted_or_assessed_at": "2026-09-01T00:00:00Z"}],
                      "linked": {"outcomes": [{"id": "88", "title": "Critical thinking",
                                               "mastery_points": 3}]}})
        if p == "courses/7/pages/intro/revisions":
            return j([{"revision_id": 3, "latest": True, "updated_at": "2026-08-01T00:00:00Z"},
                      {"revision_id": 2, "updated_at": "2026-07-25T00:00:00Z",
                       "edited_by": {"display_name": "Prof Xavier"}},
                      {"revision_id": 1, "updated_at": "2026-07-20T00:00:00Z"}])
        if p.startswith("courses/7/pages/intro/revisions/"):
            rid = p.rsplit("/", 1)[1]
            return j({"revision_id": int(rid), "title": "Intro (old)",
                      "body": f"<p>Old intro text rev {rid}</p>", "updated_at": "2026-07-25T00:00:00Z"})
        if p == "courses/7/folders":
            return j([{"id": "20", "name": "Readings", "full_name": "course files/Readings"}])
        if p == "courses/7/files":
            return j(self.files)
        return httpx.Response(404, json={"errors": [{"message": "not found"}]})
