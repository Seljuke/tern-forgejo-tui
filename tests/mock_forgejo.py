#!/usr/bin/env python3
"""Isolated loopback mock Forgejo REST API v1 server for tern-forgejo-tui E2E tests."""

import argparse
import copy
import json
import re
import threading
import time
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

HUGE_LOG_SIZE = 17 * 1024 * 1024  # 17 MiB (> 16 MiB Tern buffered body ceiling)

RAW_PR_101_DIFF = """diff --git a/src/app.luau b/src/app.luau
index 1111111..2222222 100644
--- a/src/app.luau
+++ b/src/app.luau
@@ -1,6 +1,8 @@
 local M = {}
-local timeout = 5
+local timeout = 30
 local port = cfg.port or 443
+local sep = "+++ new separator"
+local tail_limit = 524288
 function M.start()
     return port
 end
diff --git a/src/new.luau b/src/new.luau
new file mode 100644
index 0000000..3333333
--- /dev/null
+++ b/src/new.luau
@@ -0,0 +1,4 @@
+--!strict
+local tail = {}
+tail.limit = 524288
+return tail
diff --git a/src/old.luau b/src/renamed.luau
similarity index 90%
rename from src/old.luau
rename to src/renamed.luau
index 4444444..5555555 100644
--- a/src/old.luau
+++ b/src/renamed.luau
@@ -1,2 +1,2 @@
-return "old"
+return "renamed"
diff --git a/src/obsolete.luau b/src/obsolete.luau
deleted file mode 100644
index 6666666..0000000
--- a/src/obsolete.luau
+++ /dev/null
@@ -1,2 +0,0 @@
--- obsolete helper
-return nil
diff --git a/assets/logo.bin b/assets/logo.bin
index 7777777..8888888 100644
Binary files a/assets/logo.bin and b/assets/logo.bin differ
"""


class MockState:
    def __init__(self, token: str, token_file: str | None, version: str, flavor: str = "forgejo", push_on_read: int = 0, fail_once: str = "", edit_on_read: int = 0):
        self.lock = threading.Lock()
        self.token = token
        self.token_file = token_file
        self.token_gen = 1
        self.version = version
        self.flavor = flavor
        self.fail_401_remaining = 0
        self.delay_once: dict | None = None
        self.requests: list[dict] = []
        self.image_leak_hits = 0
        self.refused_status_filters = 0
        self.push_on_read = push_on_read
        self.pr_101_reads = 0
        self.fail_once = fail_once
        self.edit_on_read = edit_on_read
        self.outdated_run_queries = 0
        self.next_id = 5000
        self.port = 0

        self.user_alice = {"id": 42, "login": "alice", "full_name": "Alice Doe"}
        self.user_reviewer = {"id": 99, "login": "reviewer1", "full_name": "Bob Reviewer"}

        self.orgs = [
            {"id": 10, "username": "alice", "full_name": "Alice Workspace"},
            {"id": 11, "username": "other", "full_name": "Other Platform"},
        ]

        self.repos = {
            "alice/demo-repo": {
                "id": 501,
                "name": "demo-repo",
                "full_name": "alice/demo-repo",
                "description": "Primary Forgejo demo repository",
                "default_branch": "main",
                "allow_merge_commits": True,
                "allow_squash_merge": True,
                "allow_rebase": True,
                "allow_rebase_explicit": True,
                "allow_fast_forward_only_merge": True,
                "default_merge_style": "merge",
                "default_delete_branch_after_merge": False,
                "has_actions": True,
                "has_issues": True,
            },
            "other/platform-api": {
                "id": 502,
                "name": "platform-api",
                "full_name": "other/platform-api",
                "description": "Cross-repo platform API",
                "default_branch": "main",
                "allow_merge_commits": True,
                "allow_squash_merge": True,
                "allow_rebase": True,
                "allow_rebase_explicit": True,
                "allow_fast_forward_only_merge": False,
                "default_merge_style": "squash",
                "default_delete_branch_after_merge": True,
                "has_actions": True,
                "has_issues": True,
            },
        }

        # The search still lists this one, every other route answers 404.
        self.repos["other/gone-repo"] = {
            "id": 503,
            "name": "gone-repo",
            "full_name": "other/gone-repo",
            "description": "Deleted repository",
        }

        self.labels = {
            "alice/demo-repo": [
                {"id": 1, "name": "bug", "color": "ee0701"},
                {"id": 2, "name": "ci", "color": "0052cc"},
                {"id": 3, "name": "ready", "color": "0e8a16"},
            ],
            "other/platform-api": [
                {"id": 10, "name": "api", "color": "5319e7"},
            ],
        }

        self.workflows = {
            "alice/demo-repo": [
                {"name": "ci.yml", "path": ".forgejo/workflows/ci.yml", "type": "file"},
                {"name": "deploy.yml", "path": ".forgejo/workflows/deploy.yml", "type": "file"},
            ],
        }

        self.prs: dict[str, dict[int, dict]] = {}
        self.pr_files: dict[tuple[str, int], list[dict]] = {}
        self.pr_diffs: dict[tuple[str, int], str] = {}
        self.pr_commits: dict[tuple[str, int], list[dict]] = {}
        self.pr_reviews: dict[tuple[str, int], list[dict]] = {}
        self.review_comments: dict[int, list[dict]] = {}
        self.timelines: dict[tuple[str, int], list[dict]] = {}
        self.commit_statuses: dict[tuple[str, str], dict] = {}
        self.runs: dict[str, list[dict]] = {}
        self.run_jobs: dict[int, list[dict]] = {}
        self.job_logs: dict[int, str] = {}
        self.issues: dict[str, dict[int, dict]] = {}

    def seed(self, port: int):
        self.port = port
        origin = f"http://127.0.0.1:{port}"

        pr101_body = "\n".join(
            [
                "Introduces rolling 512 KiB tail buffer for Forgejo Actions logs.",
                "",
                f"![leak]({origin}/leak.png)",
                f'<img src="{origin}/badge.svg" alt="status-badge" />',
                "",
                "Related links:",
                "- [PR #102 Files](https://forgejo.mock.local/alice/demo-repo/pulls/102/files)",
                "- [Issue #11](https://forgejo.mock.local/alice/demo-repo/issues/11)",
                "- [Run #8501](https://forgejo.mock.local/alice/demo-repo/actions/runs/8501)",
                "- [Job #9501](https://forgejo.mock.local/alice/demo-repo/actions/runs/8501/jobs/0)",
                "- [GitHub External PR](https://github.com/octocat/hello-world/pulls/999)",
                "",
                "```sh",
                'echo "untrusted code block must not expose run button"',
                "```",
            ]
        )

        self.prs = {
            "alice/demo-repo": {
                100: {
                    "id": 1000,
                    "number": 100,
                    # Byte 47 of "#100 · <title>" falls inside the last é.
                    "title": "Détection des fichiers binaires, répétée",
                    "body": "Changes a text file that mentions binary patches.",
                    "state": "open",
                    "merged": False,
                    "draft": False,
                    "mergeable": True,
                    "user": self.user_reviewer,
                    "assignees": [],
                    "requested_reviewers": [],
                    "labels": [],
                    "head": {
                        "ref": "feat/binary-check",
                        "sha": "1111100011111000111110001111100011111000",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "base": {
                        "ref": "main",
                        "sha": "bbbb0000bbbb0000bbbb0000bbbb0000bbbb0000",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "comments": 0,
                    "created_at": "2026-04-08T10:00:00Z",
                    "updated_at": "2026-04-14T10:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/pulls/100",
                },
                101: {
                    "id": 1001,
                    "number": 101,
                    "title": "Add streaming log support",
                    "body": pr101_body,
                    "state": "open",
                    "merged": False,
                    "draft": False,
                    "mergeable": True,
                    "user": self.user_reviewer,
                    "assignees": [self.user_alice],
                    "requested_reviewers": [self.user_alice],
                    "labels": [self.labels["alice/demo-repo"][1]],
                    "head": {
                        "ref": "feat/streaming-logs",
                        "sha": "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "base": {
                        "ref": "main",
                        "sha": "bbbb0000bbbb0000bbbb0000bbbb0000bbbb0000",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "comments": 2,
                    "created_at": "2026-04-10T10:00:00Z",
                    "updated_at": "2026-04-15T12:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/pulls/101",
                },
                102: {
                    "id": 1002,
                    "number": 102,
                    "title": "Ready to merge feature",
                    "body": "Dedicated PR for verifying POST /merge payload.",
                    "state": "open",
                    "merged": False,
                    "draft": False,
                    "mergeable": True,
                    "user": self.user_alice,
                    "assignees": [],
                    "requested_reviewers": [self.user_reviewer],
                    "labels": [self.labels["alice/demo-repo"][2]],
                    "head": {
                        "ref": "feat/ready-merge",
                        "sha": "2222102200002222102200002222102200002222",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "base": {
                        "ref": "main",
                        "sha": "bbbb0000bbbb0000bbbb0000bbbb0000bbbb0000",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "comments": 1,
                    "created_at": "2026-04-11T10:00:00Z",
                    "updated_at": "2026-04-15T11:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/pulls/102",
                },
                103: {
                    "id": 1003,
                    "number": 103,
                    "title": "Stale SHA merge conflict check",
                    "body": "Dedicated PR returning HTTP 409 on POST /merge.",
                    "state": "open",
                    "merged": False,
                    "draft": False,
                    "mergeable": True,
                    "user": self.user_alice,
                    "assignees": [],
                    "requested_reviewers": [],
                    "labels": [],
                    "head": {
                        "ref": "feat/stale-sha",
                        "sha": "3333103300003333103300003333103300003333",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "base": {
                        "ref": "main",
                        "sha": "bbbb0000bbbb0000bbbb0000bbbb0000bbbb0000",
                        "repo": self.repos["alice/demo-repo"],
                    },
                    "comments": 0,
                    "created_at": "2026-04-12T10:00:00Z",
                    "updated_at": "2026-04-15T10:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/pulls/103",
                },
            },
            "other/platform-api": {
                201: {
                    "id": 2001,
                    "number": 201,
                    "title": "Cross-project API gateway update",
                    "body": "Updates gateway routes across repositories.",
                    "state": "open",
                    "merged": False,
                    "draft": False,
                    "mergeable": True,
                    "user": self.user_alice,
                    "assignees": [self.user_alice],
                    "requested_reviewers": [],
                    "labels": [self.labels["other/platform-api"][0]],
                    "head": {
                        "ref": "feat/gateway",
                        "sha": "4444201000004444201000004444201000004444",
                        "repo": self.repos["other/platform-api"],
                    },
                    "base": {
                        "ref": "main",
                        "sha": "bbbb0000bbbb0000bbbb0000bbbb0000bbbb0000",
                        "repo": self.repos["other/platform-api"],
                    },
                    "comments": 4,
                    "created_at": "2026-04-09T10:00:00Z",
                    "updated_at": "2026-04-15T09:00:00Z",
                    "html_url": "https://forgejo.mock.local/other/platform-api/pulls/201",
                },
            },
        }

        self.pr_files = {
            ("alice/demo-repo", 100): [
                {"filename": "src/diff.luau", "status": "modified", "additions": 2, "deletions": 0},
                {"filename": "assets/logo.bin", "status": "modified", "additions": 0, "deletions": 0},
                {"filename": "assets/icon.bin", "status": "modified", "additions": 0, "deletions": 0},
            ],
            ("alice/demo-repo", 101): [
                {"filename": "src/app.luau", "status": "modified", "additions": 3, "deletions": 1},
                {"filename": "src/new.luau", "status": "added", "additions": 4, "deletions": 0},
                {
                    "filename": "src/renamed.luau",
                    "previous_filename": "src/old.luau",
                    "status": "renamed",
                    "additions": 1,
                    "deletions": 1,
                },
                {"filename": "src/obsolete.luau", "status": "deleted", "additions": 0, "deletions": 2},
                {"filename": "assets/logo.bin", "status": "modified", "additions": 0, "deletions": 0},
            ],
            ("alice/demo-repo", 102): [
                {"filename": "README.md", "status": "modified", "additions": 1, "deletions": 0},
            ],
            ("alice/demo-repo", 103): [
                {"filename": "README.md", "status": "modified", "additions": 1, "deletions": 0},
            ],
        }
        self.pr_files[("alice/demo-repo", 100)] += [
            {"filename": f"data/part-{i:03}.bin", "status": "modified", "additions": 0, "deletions": 0} for i in range(1, 109)
        ]
        self.pr_diffs = {
            ("alice/demo-repo", 100): (
                "diff --git a/src/diff.luau b/src/diff.luau\n"
                "--- a/src/diff.luau\n"
                "+++ b/src/diff.luau\n"
                "@@ -1 +1,3 @@\n"
                " local M = {}\n"
                '+M.TEXT_MARK = "Binary files "\n'
                '+M.PATCH_MARK = "GIT binary patch"\n'
                "diff --git a/assets/logo.bin b/assets/logo.bin\n"
                "Binary files a/assets/logo.bin and b/assets/logo.bin differ\n"
                "diff --git a/assets/icon.bin b/assets/icon.bin\n"
                "GIT binary patch\n"
                "literal 1\nIcmZPo000310RR91\n\nliteral 1\nIcmZPo000310RR91\n\n"
            ),
            ("alice/demo-repo", 101): RAW_PR_101_DIFF,
            ("alice/demo-repo", 102): (
                "diff --git a/README.md b/README.md\n"
                "--- a/README.md\n"
                "+++ b/README.md\n"
                "@@ -1 +1,2 @@\n"
                " # Demo\n"
                "+Ready to merge\n"
            ),
            ("alice/demo-repo", 103): (
                "diff --git a/README.md b/README.md\n"
                "--- a/README.md\n"
                "+++ b/README.md\n"
                "@@ -1 +1,2 @@\n"
                " # Demo\n"
                "+Stale SHA\n"
            ),
        }

        self.pr_commits = {
            ("alice/demo-repo", 101): [
                {
                    "sha": "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010",
                    "commit": {
                        "message": "Add streaming tail buffer\n\nKeeps last 512 KiB of huge logs.",
                        "author": {"name": "Bob Reviewer", "date": "2026-04-15T11:30:00Z"},
                    },
                    "author": self.user_reviewer,
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/commit/aaaa1010",
                },
                {
                    "sha": "aaaa1009aaaa1009aaaa1009aaaa1009aaaa1009",
                    "commit": {
                        "message": "Handle UTF-8 boundary on truncation",
                        "author": {"name": "Bob Reviewer", "date": "2026-04-15T10:30:00Z"},
                    },
                    "author": self.user_reviewer,
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/commit/aaaa1009",
                },
            ],
            ("alice/demo-repo", 102): [
                {
                    "sha": "2222102200002222102200002222102200002222",
                    "commit": {
                        "message": "Prepare release feature",
                        "author": {"name": "Alice Doe", "date": "2026-04-15T10:00:00Z"},
                    },
                    "author": self.user_alice,
                }
            ],
        }

        # Pull request 100 has more of everything than one page holds.
        self.pr_commits[("alice/demo-repo", 100)] = [
            {
                "sha": f"{i:08x}" * 5,
                "commit": {"message": f"Commit number {i}", "author": {"name": "Bob Reviewer", "date": "2026-04-08T10:00:00Z"}},
                "author": self.user_reviewer,
            }
            for i in range(1, 61)
        ]

        self.pr_reviews = {
            ("alice/demo-repo", 100): [
                {
                    "id": 3200 + i,
                    "user": self.user_reviewer,
                    "body": "",
                    "state": "COMMENT",
                    "dismissed": False,
                    "comments_count": 1,
                    "submitted_at": "2026-04-09T10:00:00Z",
                }
                for i in range(1, 61)
            ],
            ("alice/demo-repo", 101): [
                {
                    "id": 3001,
                    "user": self.user_reviewer,
                    "body": "",
                    "state": "COMMENT",
                    "dismissed": False,
                    "comments_count": 1,
                    "submitted_at": "2026-04-15T11:45:00Z",
                }
            ],
        }
        self.review_comments = {
            **{
                3200 + i: [
                    {
                        "id": 3300 + i,
                        "pull_request_review_id": 3200 + i,
                        "path": "src/diff.luau",
                        "position": i,
                        "original_position": i,
                        "body": f"Inline remark {i}.",
                        "user": self.user_reviewer,
                        "resolver": None,
                        "created_at": "2026-04-09T10:00:00Z",
                    }
                ]
                for i in range(1, 61)
            },
            3001: [
                {
                    "id": 3101,
                    "pull_request_review_id": 3001,
                    "path": "src/app.luau",
                    "position": 4,
                    "original_position": 4,
                    "body": "Check timeout handling here.",
                    "user": self.user_reviewer,
                    "resolver": None,
                    "created_at": "2026-04-15T11:45:00Z",
                }
            ],
        }

        # Every way to ask for a picture that a line-by-line search for whole images misses.
        issue10_body = "\n\n".join(
            [
                f"![a[b]c]({origin}/nested.png)",
                f"![two\nlines]({origin}/multiline.png)",
                f'<img\nsrc="{origin}/split.png">',
                f"![logo]\n\n[logo]: {origin}/reference.png",
                f"!<a href=\"{origin}/joined.png\">x</a>",
                f"- item\n  ```\n![after a list]({origin}/list.png)",
                f"<div>\n```\n<img src=\"{origin}/html.png\">\n```\n</div>",
                f"[a](b`c) ![span]({origin}/span.png) `",
                f"~~~\r~~~\r![carriage return]({origin}/cr.png)",
            ]
        )
        issue10_code = "\n".join(
            [
                "Inline `![span](as-written.png)` and:",
                "",
                "````md",
                "```",
                "![block](as-written.png)",
                "```",
                "````",
                "",
                f"![after]({origin}/fence.png)",
            ]
        )

        self.timelines = {
            ("alice/demo-repo", 100): [
                {
                    "id": 4300 + i,
                    "type": "code" if i % 5 == 0 or 50 < i <= 100 else "comment",
                    "body": f"Remark {i}.",
                    "user": self.user_reviewer,
                    "created_at": "2026-04-09T10:00:00Z",
                }
                for i in range(1, 122)
            ],
            ("alice/demo-repo", 101): [
                {
                    "id": 4001,
                    "type": "comment",
                    "body": "Looks good overall",
                    "user": self.user_reviewer,
                    "created_at": "2026-04-15T11:40:00Z",
                },
                {
                    "id": 4002,
                    "type": "label",
                    "body": "added",
                    "label": self.labels["alice/demo-repo"][1],
                    "user": self.user_alice,
                    "created_at": "2026-04-15T11:42:00Z",
                },
                {
                    "id": 4003,
                    "type": "assignees",
                    "assignee": self.user_alice,
                    "removed_assignee": False,
                    "user": self.user_reviewer,
                    "created_at": "2026-04-15T11:43:00Z",
                },
            ],
            ("alice/demo-repo", 10): [
                {"id": 4201 + i, "type": kind, "body": body, "user": self.user_reviewer, "created_at": "2026-04-13T09:00:00Z"}
                for i, (kind, body) in enumerate(
                    [
                        ("comment", issue10_code),
                        ("review", "![](" + " " * 20000 + "unclosed"),
                        ("comment", f"```\n```\u2028\nx\n\n![line separator]({origin}/separator.png)\n```"),
                        ("commit_ref", f"~~~\n![note]({origin}/note.png)\n~~~"),
                        ("comment", f"```\nx\n```\f\n```\n![form feed]({origin}/formfeed.png)"),
                        ("comment", "Vec<String>\n\n```c\n#include <imgui.h>\n```"),
                        # Last, as Tern loads no picture far below the window.
                        ("comment", "<a " * 20000 + "![" * 20000),
                        ("commit_ref", "<li>" * 20000 + "[" * 20000),
                        ("comment", "![\n~~~\n" + "~" * 60000 + "`"),
                        ("comment", "End of the hostile comments"),
                    ]
                )
            ],
            ("alice/demo-repo", 11): [
                {
                    "id": 4101,
                    "type": "comment",
                    "body": "Reproduced on large Actions job log.",
                    "user": self.user_reviewer,
                    "created_at": "2026-04-14T09:00:00Z",
                },
                {
                    "id": 4102,
                    "type": "label",
                    "body": "added",
                    "label": self.labels["alice/demo-repo"][0],
                    "user": self.user_alice,
                    "created_at": "2026-04-14T09:05:00Z",
                },
            ],
        }

        self.commit_statuses = {
            ("alice/demo-repo", "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010"): {
                "state": "success",
                "statuses": [
                    {
                        "context": "ci/build",
                        "status": "success",
                        "description": "All checks passed.",
                        "target_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/8001",
                    }
                ],
            },
        }

        self.runs = {
            "alice/demo-repo": [
                {
                    "id": 8501,
                    "run_number": 51,
                    "workflow_id": "deploy.yml",
                    "title": "Deploy staging",
                    "status": "running",
                    "event": "push",
                    "prettyref": "release/v1",
                    "head_branch": "release/v1",
                    "commit_sha": "dddd8501dddd8501dddd8501dddd8501dddd8501",
                    "actor": self.user_alice,
                    "duration": 65_000_000_000,
                    "created_at": "2026-04-15T11:50:00Z",
                    "updated_at": "2026-04-15T11:55:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/8501",
                },
                {
                    "id": 8502,
                    "run_number": 52,
                    "workflow_id": "ci.yml",
                    "title": "Nightly CI",
                    "status": "success",
                    "event": "schedule",
                    "prettyref": "main",
                    "head_branch": "main",
                    "commit_sha": "eeee8502eeee8502eeee8502eeee8502eeee8502",
                    "actor": self.user_alice,
                    "duration": 120_000_000_000,
                    "created_at": "2026-04-15T08:00:00Z",
                    "updated_at": "2026-04-15T08:02:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/8502",
                },
                {
                    "id": 8001,
                    "run_number": 41,
                    "workflow_id": "ci.yml",
                    "title": "PR CI check",
                    "status": "success",
                    "event": "pull_request",
                    "prettyref": "feat/streaming-logs",
                    "head_branch": "feat/streaming-logs",
                    "commit_sha": "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010",
                    "actor": self.user_reviewer,
                    "duration": 45_000_000_000,
                    "created_at": "2026-04-15T11:32:00Z",
                    "updated_at": "2026-04-15T11:33:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/8001",
                },
                {
                    "id": 8002,
                    "run_number": 42,
                    "workflow_id": "ci.yml",
                    "title": "PR stress test",
                    "status": "failure",
                    "event": "pull_request",
                    "prettyref": "feat/streaming-logs",
                    "head_branch": "feat/streaming-logs",
                    "commit_sha": "aaaa1010aaaa1010aaaa1010aaaa1010aaaa1010",
                    "actor": self.user_reviewer,
                    "duration": 90_000_000_000,
                    "created_at": "2026-04-15T11:35:00Z",
                    "updated_at": "2026-04-15T11:37:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/8002",
                },
                {
                    "id": 7901,
                    "run_number": 40,
                    "workflow_id": "ci.yml",
                    "title": "Waiting for a runner",
                    "status": "waiting",
                    "event": "push",
                    "prettyref": "main",
                    "head_branch": "main",
                    "commit_sha": "cccc7901cccc7901cccc7901cccc7901cccc7901",
                    "actor": self.user_alice,
                    "duration": 0,
                    "created_at": "2026-04-15T07:00:00Z",
                    "updated_at": "2026-04-15T07:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/7901",
                },
                {
                    "id": 7801,
                    "run_number": 39,
                    "workflow_id": "deploy.yml",
                    "title": "Blocked by concurrency group",
                    "status": "blocked",
                    "event": "push",
                    "prettyref": "main",
                    "head_branch": "main",
                    "commit_sha": "bbbb7801bbbb7801bbbb7801bbbb7801bbbb7801",
                    "actor": self.user_alice,
                    "duration": 0,
                    "created_at": "2026-04-15T06:00:00Z",
                    "updated_at": "2026-04-15T06:00:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/7801",
                },
                {
                    "id": 7701,
                    "run_number": 38,
                    "workflow_id": "ci.yml",
                    "title": "Superseded build",
                    "status": "cancelled",
                    "event": "push",
                    "prettyref": "main",
                    "head_branch": "main",
                    "commit_sha": "aaaa7701aaaa7701aaaa7701aaaa7701aaaa7701",
                    "actor": self.user_alice,
                    "duration": 5_000_000_000,
                    "created_at": "2026-04-15T05:00:00Z",
                    "updated_at": "2026-04-15T05:00:05Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/actions/runs/7701",
                },
            ],
        }

        self.run_jobs = {
            8502: [
                {"id": 9600 + i, "name": f"matrix-{i}", "status": "success", "runs_on": ["ubuntu-latest"], "needs": []}
                for i in range(1, 61)
            ],
            7701: [
                {"id": 9001, "name": "publish", "status": "skipped", "runs_on": ["ubuntu-latest"], "needs": []},
            ],
            8501: [
                {"id": 9501, "name": "deploy-staging", "status": "running", "runs_on": ["ubuntu-latest"], "needs": []},
                {"id": 9502, "name": "smoke", "status": "waiting", "runs_on": ["ubuntu-latest"], "needs": ["deploy-staging"]},
            ],
            8001: [
                {"id": 9101, "name": "unit-tests", "status": "success", "runs_on": ["ubuntu-latest"], "needs": []},
            ],
            8002: [
                {"id": 9201, "name": "lint", "status": "success", "runs_on": ["ubuntu-latest"], "needs": []},
                {"id": 9202, "name": "huge-log", "status": "failure", "runs_on": ["ubuntu-latest"], "needs": ["lint"]},
            ],
        }

        self.job_logs = {
            9501: "\x1b[32m==> Deploying staging\x1b[0m\nDEPLOY_STAGING_LOG_OK\n",
            9502: "Waiting for deploy-staging...\n",
            9101: "\x1b[32mPASS\x1b[0m all unit tests\n",
            9201: "Lint clean.\n",
        }

        issue11_body = "\n".join(
            [
                "Investigate rolling buffer behavior on 17 MiB Actions logs.",
                "",
                f"![issue-leak]({origin}/issue-leak.png)",
                "",
                "```sh",
                'echo "must not render run button"',
                "```",
            ]
        )

        self.issues = {
            "alice/demo-repo": {
                10: {
                    "id": 7010,
                    "number": 10,
                    "title": "Hostile Markdown",
                    "body": issue10_body,
                    "state": "open",
                    "user": self.user_reviewer,
                    "assignees": [],
                    "labels": [],
                    "comments": 4,
                    "created_at": "2026-04-12T08:00:00Z",
                    "updated_at": "2026-04-13T09:05:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/issues/10",
                    "repository": {"full_name": "alice/demo-repo"},
                },
                11: {
                    "id": 7011,
                    "number": 11,
                    "title": "Track streaming tail memory ceiling",
                    "body": issue11_body,
                    "state": "open",
                    "user": self.user_alice,
                    "assignees": [self.user_alice],
                    "labels": [self.labels["alice/demo-repo"][0]],
                    "comments": 1,
                    "created_at": "2026-04-13T08:00:00Z",
                    "updated_at": "2026-04-14T09:05:00Z",
                    "html_url": "https://forgejo.mock.local/alice/demo-repo/issues/11",
                    "repository": {"full_name": "alice/demo-repo"},
                },
            },
            "other/platform-api": {
                21: {
                    "id": 7021,
                    "number": 21,
                    "title": "Global API issue",
                    "body": "API tracking issue.",
                    "state": "open",
                    "user": self.user_alice,
                    "assignees": [],
                    "labels": [self.labels["other/platform-api"][0]],
                    "comments": 0,
                    "created_at": "2026-04-12T08:00:00Z",
                    "updated_at": "2026-04-14T08:00:00Z",
                    "html_url": "https://forgejo.mock.local/other/platform-api/issues/21",
                    "repository": {"full_name": "other/platform-api"},
                },
            },
        }

    def push_to_pr_101(self):
        """A commit, its run and a comment arrive on pull request 101."""
        repo, sha = "alice/demo-repo", "dddd1011" * 5
        pr = self.prs[repo][101]
        pr["head"]["sha"] = sha
        pr["updated_at"] = "2026-04-15T13:00:00Z"
        pr["comments"] += 1
        self.pr_diffs[(repo, 101)] = RAW_PR_101_DIFF.replace("local timeout = 30", "local timeout = 45")
        self.timelines[(repo, 101)].append(
            {
                "id": 4199,
                "type": "comment",
                "body": "Raised the timeout again.",
                "user": self.user_reviewer,
                "created_at": "2026-04-15T13:00:00Z",
            }
        )
        run = next(r for r in self.runs[repo] if r["id"] == 8001)
        self.runs[repo].insert(0, {**run, "id": 8003, "run_number": 43, "commit_sha": sha})
        self.run_jobs[8003] = [{"id": 9510, "name": "check-after-push", "status": "success", "runs_on": [], "needs": []}]

    def edit_pr_101_comments(self):
        """A comment is edited and a thread resolved, neither of which moves the pull request's updated_at."""
        self.timelines[("alice/demo-repo", 101)][0]["body"] = "Looks good after a second read"
        self.review_comments[3001][0]["resolver"] = self.user_reviewer

    def alloc_id(self) -> int:
        self.next_id += 1
        return self.next_id

    def major_version(self) -> int:
        m = re.match(r"^v?(\d+)", self.version)
        return int(m.group(1)) if m else 17


def sort_items(items: list[dict], sort_param: str | None) -> list[dict]:
    out = list(items)
    if sort_param == "leastupdate":
        out.sort(key=lambda x: x.get("updated_at") or "")
    elif sort_param == "mostcomment":
        out.sort(key=lambda x: x.get("comments", 0), reverse=True)
    elif sort_param == "leastcomment":
        out.sort(key=lambda x: x.get("comments", 0))
    elif sort_param == "oldest":
        out.sort(key=lambda x: x.get("number", 0))
    elif sort_param == "latest":
        out.sort(key=lambda x: x.get("number", 0), reverse=True)
    else:
        out.sort(key=lambda x: x.get("updated_at") or "", reverse=True)
    return out


# Forgejo reports one status per run or job and filters on the same names.
FORGEJO_STATUS_FILTERS = {
    s: {s} for s in ("unknown", "waiting", "running", "success", "failure", "cancelled", "skipped", "blocked")
}

# Gitea (routers/api/v1/shared/action.go) accepts GitHub's names instead.
GITEA_STATUS_FILTERS = {
    "pending": {"blocked"},
    "waiting": {"blocked"},
    "requested": {"blocked"},
    "action_required": {"blocked"},
    "queued": {"waiting"},
    "in_progress": {"running"},
    "completed": {"success", "failure", "skipped", "cancelled"},
    "success": {"success"},
    "failure": {"failure"},
    "skipped": {"skipped"},
    "neutral": {"skipped"},
    "cancelled": {"cancelled"},
    "timed_out": {"cancelled"},
}


def gitea_status(status: str) -> dict:
    active = {"waiting": "queued", "blocked": "pending", "running": "in_progress"}.get(status)
    if active:
        return {"status": active}
    return {"status": "completed", "conclusion": status}


def gitea_run(run: dict) -> dict:
    return {
        "id": run["id"],
        "run_number": run["run_number"],
        "display_title": run["title"],
        "path": f"{run['workflow_id']}@refs/heads/{run['head_branch']}",
        "event": run["event"],
        "head_branch": run["head_branch"],
        "head_sha": run["commit_sha"],
        "actor": run["actor"],
        "trigger_actor": run["actor"],
        "created_at": run["created_at"],
        "started_at": run["created_at"],
        "completed_at": run["updated_at"],
        "updated_at": run["updated_at"],
        "html_url": run["html_url"],
        **gitea_status(run["status"]),
    }


def gitea_job(job: dict) -> dict:
    return {
        "id": job["id"],
        "name": job["name"],
        "labels": job["runs_on"],
        "runner_name": "mock-runner",
        **gitea_status(job["status"]),
    }


def make_handler(state: MockState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            return

        def _send_json(self, status: int, payload, extra_headers: dict | None = None):
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _send_text(self, status: int, text: str, extra_headers: dict | None = None):
            raw = text.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _send_page(self, items: list, query: dict, total: int | None = None):
            """One page, with the total of all pages unless the server is known to report another."""
            limit = min(int(query.get("limit", 50)), 50)
            start = (int(query.get("page", 1)) - 1) * limit
            self._send_json(200, items[start : start + limit], {"X-Total-Count": str(len(items) if total is None else total)})

        def _read_body_json(self):
            clen = int(self.headers.get("Content-Length") or "0")
            if clen <= 0:
                return None
            raw = self.rfile.read(clen)
            try:
                return json.loads(raw.decode("utf-8"))
            except Exception:
                return None

        def _handle_control(self, method: str, path: str, body):
            if path == "/__requests" and method == "GET":
                with state.lock:
                    data = list(state.requests)
                self._send_json(200, data)
                return True
            if path == "/__reset_requests" and method == "POST":
                with state.lock:
                    state.requests.clear()
                self._send_json(200, {"ok": True})
                return True
            if path == "/__stats" and method == "GET":
                with state.lock:
                    stats = {
                        "image_leak_hits": state.image_leak_hits,
                        "refused_status_filters": state.refused_status_filters,
                        "outdated_run_queries": state.outdated_run_queries,
                        "request_count": len(state.requests),
                        # "GET /pulls/101" -> how often, for one repository and without the query.
                        "hits": Counter(
                            f"{r['method']} " + re.sub(r"^/api/v1(/repos/[^/]+/[^/]+)?", "", r["path"]) for r in state.requests
                        ),
                        "version": state.version,
                        "token_gen": state.token_gen,
                    }
                self._send_json(200, stats)
                return True
            if path == "/__rotate_token" and method == "POST":
                new_tok = (body or {}).get("token", "")
                write_file = bool((body or {}).get("write_file", False))
                with state.lock:
                    state.token = new_tok
                    state.token_gen += 1
                    if write_file and state.token_file:
                        with open(state.token_file, "w", encoding="utf-8") as fh:
                            fh.write(new_tok + "\n")
                self._send_json(200, {"ok": True, "token_gen": state.token_gen})
                return True
            if path == "/__fail_401_once" and method == "POST":
                cnt = int((body or {}).get("count", 1))
                with state.lock:
                    state.fail_401_remaining = cnt
                self._send_json(200, {"ok": True, "count": cnt})
                return True
            if path == "/__set_version" and method == "POST":
                ver = str((body or {}).get("version", "17.0.3"))
                with state.lock:
                    state.version = ver
                self._send_json(200, {"ok": True, "version": ver})
                return True
            if path == "/__delay_once" and method == "POST":
                with state.lock:
                    state.delay_once = {
                        "path_contains": str((body or {}).get("path_contains", "")),
                        "ms": int((body or {}).get("ms", 0)),
                    }
                self._send_json(200, {"ok": True})
                return True
            if path.endswith(".png") or path.endswith(".svg"):
                with state.lock:
                    state.image_leak_hits += 1
                self._send_text(200, "")
                return True
            return False

        def _dispatch(self, method: str):
            parsed = urlparse(self.path)
            path = parsed.path
            raw_qs = parse_qs(parsed.query, keep_blank_values=True)
            query = {k: v[-1] for k, v in raw_qs.items()}
            body = self._read_body_json() if method in ("POST", "PATCH", "PUT") else None

            if self._handle_control(method, path, body):
                return

            # Optional one-shot artificial delay for stale race testing.
            delay_ms = 0
            with state.lock:
                if state.delay_once and state.delay_once["path_contains"] in path:
                    delay_ms = state.delay_once["ms"]
                    state.delay_once = None
            if delay_ms > 0:
                time.sleep(delay_ms / 1000.0)

            # Auth validation (never store raw Authorization header).
            auth_hdr = self.headers.get("Authorization") or ""
            with state.lock:
                expected = f"token {state.token}"
                forced_401 = False
                if state.fail_401_remaining > 0:
                    state.fail_401_remaining -= 1
                    forced_401 = True
                auth_ok = (not forced_401) and (auth_hdr == expected)
                rec = {
                    "method": method,
                    "path": path,
                    "query": query,
                    "body": body,
                    "auth_ok": auth_ok,
                    "token_gen": state.token_gen,
                }
                state.requests.append(rec)

            if not auth_ok:
                self._send_json(401, {"message": "user should be logged in"})
                return

            if not path.startswith("/api/v1"):
                self._send_json(404, {"message": "Not Found"})
                return
            api = path[len("/api/v1") :]

            # /version & /user & /user/orgs & /repos/search
            if api == "/version" and method == "GET":
                with state.lock:
                    v = state.version
                self._send_json(200, {"version": v})
                return

            if api == "/user" and method == "GET":
                self._send_json(200, state.user_alice)
                return

            if api == "/user/orgs" and method == "GET":
                self._send_json(200, state.orgs)
                return

            if api == "/repos/search" and method == "GET":
                q = query.get("q", "").lower()
                res = []
                for repo in state.repos.values():
                    if not q or q in repo["full_name"].lower() or q in repo["description"].lower():
                        res.append(repo)
                self._send_json(200, {"ok": True, "data": res})
                return

            # Global / cross-repo issues & pulls search: /repos/issues/search
            if api == "/repos/issues/search" and method == "GET":
                kind = query.get("type", "issues")
                st_filter = query.get("state", "open")
                q = query.get("q", "").lower()
                owner = query.get("owner", "").lower()
                page = int(query.get("page", "1"))

                items = []
                with state.lock:
                    if kind == "pulls":
                        for rpath, pr_map in state.prs.items():
                            if owner and not rpath.lower().startswith(owner + "/"):
                                continue
                            for pr in pr_map.values():
                                if st_filter != "all" and pr["state"] != st_filter:
                                    continue
                                if q and q not in pr["title"].lower() and q not in pr["body"].lower():
                                    continue
                                item = copy.deepcopy(pr)
                                item["repository"] = {"full_name": rpath}
                                item["pull_request"] = {"merged": pr["merged"], "draft": pr["draft"]}
                                items.append(item)
                    else:
                        for rpath, iss_map in state.issues.items():
                            if owner and not rpath.lower().startswith(owner + "/"):
                                continue
                            for iss in iss_map.values():
                                if st_filter != "all" and iss["state"] != st_filter:
                                    continue
                                if q and q not in iss["title"].lower() and q not in iss["body"].lower():
                                    continue
                                items.append(copy.deepcopy(iss))

                items = sort_items(items, query.get("sort"))
                # For global pulls search (no owner filter and no search query), paginate 3 per page
                # WITHOUT X-Total-Count and WITH RFC 5988 Link header so Prev/Next fallback is verified!
                if kind == "pulls" and not owner and not q:
                    per_page = 3
                    start = (page - 1) * per_page
                    page_items = items[start : start + per_page]
                    headers = {}
                    links = []
                    if start + per_page < len(items):
                        links.append(f'<http://127.0.0.1:{state.port}/api/v1/repos/issues/search?page={page+1}>; rel="next"')
                    if page > 1:
                        links.append(f'<http://127.0.0.1:{state.port}/api/v1/repos/issues/search?page={page-1}>; rel="prev"')
                    if links:
                        headers["Link"] = ", ".join(links)
                    self._send_json(200, page_items, headers)
                    return

                self._send_json(200, items, {"X-Total-Count": str(len(items))})
                return

            # Repo-scoped routes: /repos/{owner}/{repo}...
            m = re.match(r"^/repos/([^/]+)/([^/]+)(.*)$", api)
            if not m:
                self._send_json(404, {"message": "Not Found"})
                return
            repo_path = f"{unquote(m.group(1))}/{unquote(m.group(2))}"
            sub = m.group(3)

            with state.lock:
                fail = state.fail_once != "" and state.fail_once in (sub, f"{sub}?page={query.get('page')}")
                if fail:
                    state.fail_once = ""
            if fail:
                self._send_json(500, {"message": "Injected failure"})
                return

            if repo_path not in state.repos or repo_path == "other/gone-repo":
                self._send_json(404, {"message": "Repository not found"})
                return

            # Repo metadata
            if sub == "" and method == "GET":
                self._send_json(200, state.repos[repo_path])
                return

            # Labels
            if sub == "/labels" and method == "GET":
                self._send_json(200, state.labels.get(repo_path, []))
                return

            # Workflow files discovery
            if sub == "/contents/.forgejo/workflows" and method == "GET":
                self._send_json(200, state.workflows.get(repo_path, []))
                return

            # Commit status
            m_st = re.match(r"^/commits/([^/]+)/status$", sub)
            if m_st and method == "GET":
                sha = unquote(m_st.group(1))
                st_data = state.commit_statuses.get((repo_path, sha), {"state": "", "statuses": []})
                self._send_json(200, st_data)
                return

            # PR list: GET /pulls
            if sub == "/pulls" and method == "GET":
                st_filter = query.get("state", "open")
                poster = query.get("poster", "").lower()
                with state.lock:
                    items = []
                    for pr in state.prs.get(repo_path, {}).values():
                        if st_filter != "all" and pr["state"] != st_filter:
                            continue
                        if poster and pr["user"]["login"].lower() != poster:
                            continue
                        items.append(copy.deepcopy(pr))
                items = sort_items(items, query.get("sort"))
                self._send_json(200, items, {"X-Total-Count": str(len(items))})
                return

            # Raw unified .diff: GET /pulls/{n}.diff
            m_diff = re.match(r"^/pulls/(\d+)\.diff$", sub)
            if m_diff and method == "GET":
                num = int(m_diff.group(1))
                text = state.pr_diffs.get((repo_path, num))
                if text is None:
                    self._send_text(404, "Not Found")
                    return
                self._send_text(200, text)
                return

            # PR single: GET / PATCH /pulls/{n}
            m_pr = re.match(r"^/pulls/(\d+)$", sub)
            if m_pr:
                num = int(m_pr.group(1))
                with state.lock:
                    pr = state.prs.get(repo_path, {}).get(num)
                    if pr is None:
                        self._send_json(404, {"message": "Pull request not found"})
                        return
                    if method == "GET":
                        if num == 101:
                            state.pr_101_reads += 1
                            if state.pr_101_reads == state.push_on_read:
                                state.push_to_pr_101()
                            if state.pr_101_reads == state.edit_on_read:
                                state.edit_pr_101_comments()
                        self._send_json(200, copy.deepcopy(pr))
                        return
                    if method == "PATCH":
                        if "title" in (body or {}):
                            t = str(body["title"])
                            pr["title"] = t
                            pr["draft"] = t.lower().startswith("wip:") or t.lower().startswith("draft:")
                        if "state" in (body or {}):
                            pr["state"] = str(body["state"])
                        pr["updated_at"] = "2026-04-15T12:30:00Z"
                        self._send_json(200, copy.deepcopy(pr))
                        return

            # PR files
            m_files = re.match(r"^/pulls/(\d+)/files$", sub)
            if m_files and method == "GET":
                num = int(m_files.group(1))
                files = state.pr_files.get((repo_path, num), [])
                limit = int(query.get("limit", 50))
                start = (int(query.get("page", 1)) - 1) * limit
                has_more = start + limit < len(files)
                self._send_json(200, files[start : start + limit], {"X-HasMore": str(has_more).lower()})
                return

            # PR commits
            m_commits = re.match(r"^/pulls/(\d+)/commits$", sub)
            if m_commits and method == "GET":
                num = int(m_commits.group(1))
                self._send_page(state.pr_commits.get((repo_path, num), []), query)
                return

            # PR merge
            m_merge = re.match(r"^/pulls/(\d+)/merge$", sub)
            if m_merge and method == "POST":
                num = int(m_merge.group(1))
                if num == 103:
                    self._send_json(409, {"message": "Head commit SHA mismatch (409)"})
                    return
                with state.lock:
                    pr = state.prs.get(repo_path, {}).get(num)
                    if pr is None:
                        self._send_json(404, {"message": "Pull request not found"})
                        return
                    if not (body or {}).get("merge_when_checks_succeed"):
                        pr["merged"] = True
                        pr["state"] = "closed"
                self._send_json(200, {"merged": True})
                return

            # PR reviews list & create
            m_rev = re.match(r"^/pulls/(\d+)/reviews$", sub)
            if m_rev:
                num = int(m_rev.group(1))
                with state.lock:
                    revs = state.pr_reviews.setdefault((repo_path, num), [])
                    if method == "GET":
                        self._send_page(copy.deepcopy(revs), query)
                        return
                    if method == "POST":
                        rid = state.alloc_id()
                        inline_comments = (body or {}).get("comments") or []
                        ev_state = str((body or {}).get("event", "COMMENT")).upper()
                        rev_body = str((body or {}).get("body", ""))
                        rev_obj = {
                            "id": rid,
                            "user": state.user_alice,
                            "body": rev_body,
                            "state": ev_state,
                            "dismissed": False,
                            "comments_count": len(inline_comments),
                            "submitted_at": "2026-04-15T12:20:00Z",
                        }
                        revs.append(rev_obj)
                        if inline_comments:
                            stored = []
                            for ic in inline_comments:
                                stored.append(
                                    {
                                        "id": state.alloc_id(),
                                        "pull_request_review_id": rid,
                                        "path": ic.get("path", ""),
                                        "position": int(ic.get("new_position") or 0),
                                        "original_position": int(ic.get("old_position") or 0),
                                        "body": ic.get("body", ""),
                                        "user": state.user_alice,
                                        "resolver": None,
                                        "created_at": "2026-04-15T12:20:00Z",
                                    }
                                )
                            state.review_comments[rid] = stored
                        if rev_body.strip():
                            state.timelines.setdefault((repo_path, num), []).append(
                                {
                                    "id": state.alloc_id(),
                                    "type": "review",
                                    "body": rev_body,
                                    "user": state.user_alice,
                                    "review_id": rid,
                                    "created_at": "2026-04-15T12:20:00Z",
                                }
                            )
                        self._send_json(200, rev_obj)
                        return

            # Review comments
            m_rc = re.match(r"^/pulls/(\d+)/reviews/(\d+)/comments$", sub)
            if m_rc and method == "GET":
                rid = int(m_rc.group(2))
                with state.lock:
                    data = copy.deepcopy(state.review_comments.get(rid, []))
                self._send_json(200, data)
                return

            # Review dismissal
            m_dis = re.match(r"^/pulls/(\d+)/reviews/(\d+)/dismissals$", sub)
            if m_dis and method == "POST":
                num = int(m_dis.group(1))
                rid = int(m_dis.group(2))
                with state.lock:
                    for r in state.pr_reviews.get((repo_path, num), []):
                        if r["id"] == rid:
                            r["dismissed"] = True
                            self._send_json(200, copy.deepcopy(r))
                            return
                self._send_json(404, {"message": "Review not found"})
                return

            # Issues (and repo-scoped pulls search via /issues?type=pulls)
            if sub == "/issues":
                if method == "GET":
                    kind = query.get("type", "issues")
                    st_filter = query.get("state", "open")
                    q = query.get("q", "").lower()
                    created_by = query.get("created_by", "").lower()
                    assigned_by = query.get("assigned_by", "").lower()
                    with state.lock:
                        source = state.prs.get(repo_path, {}) if kind == "pulls" else state.issues.get(repo_path, {})
                        items = []
                        for it in source.values():
                            if st_filter != "all" and it["state"] != st_filter:
                                continue
                            if q and q not in it["title"].lower() and q not in it["body"].lower():
                                continue
                            if created_by and it["user"]["login"].lower() != created_by:
                                continue
                            if assigned_by:
                                names = [a["login"].lower() for a in it.get("assignees") or []]
                                if assigned_by not in names:
                                    continue
                            items.append(copy.deepcopy(it))
                    items = sort_items(items, query.get("sort"))
                    self._send_json(200, items, {"X-Total-Count": str(len(items))})
                    return
                if method == "POST":
                    with state.lock:
                        iss_map = state.issues.setdefault(repo_path, {})
                        new_num = max(iss_map.keys(), default=10) + 1
                        label_ids = (body or {}).get("labels") or []
                        repo_lbls = {lbl["id"]: lbl for lbl in state.labels.get(repo_path, [])}
                        resolved_lbls = [repo_lbls[lid] for lid in label_ids if lid in repo_lbls]
                        new_iss = {
                            "id": state.alloc_id(),
                            "number": new_num,
                            "title": str((body or {}).get("title", "")),
                            "body": str((body or {}).get("body", "")),
                            "state": "open",
                            "user": state.user_alice,
                            "assignees": [],
                            "labels": resolved_lbls,
                            "comments": 0,
                            "created_at": "2026-04-15T12:40:00Z",
                            "updated_at": "2026-04-15T12:40:00Z",
                            "html_url": f"https://forgejo.mock.local/{repo_path}/issues/{new_num}",
                            "repository": {"full_name": repo_path},
                        }
                        iss_map[new_num] = new_iss
                        state.timelines[(repo_path, new_num)] = []
                    self._send_json(201, copy.deepcopy(new_iss))
                    return

            # Single issue GET / PATCH
            m_iss = re.match(r"^/issues/(\d+)$", sub)
            if m_iss:
                num = int(m_iss.group(1))
                with state.lock:
                    iss = state.issues.get(repo_path, {}).get(num)
                    if iss is None:
                        self._send_json(404, {"message": "Issue not found"})
                        return
                    if method == "GET":
                        self._send_json(200, copy.deepcopy(iss))
                        return
                    if method == "PATCH":
                        if "state" in (body or {}):
                            iss["state"] = str(body["state"])
                        iss["updated_at"] = "2026-04-15T12:45:00Z"
                        self._send_json(200, copy.deepcopy(iss))
                        return

            # Timeline GET
            m_tl = re.match(r"^/issues/(\d+)/timeline$", sub)
            if m_tl and method == "GET":
                num = int(m_tl.group(1))
                with state.lock:
                    items = copy.deepcopy(state.timelines.get((repo_path, num), []))
                if state.flavor == "gitea":
                    # Gitea 28 drops inline comments after cutting the page and counts what is left of it.
                    limit = min(int(query.get("limit", 50)), 50)
                    start = (int(query.get("page", 1)) - 1) * limit
                    items = [ev for ev in items[start : start + limit] if ev["type"] != "code"]
                    self._send_json(200, items, {"X-Total-Count": str(len(items))})
                    return
                self._send_page([ev for ev in items if ev["type"] != "code"], query)
                return

            # Issue / PR comment POST
            m_cm = re.match(r"^/issues/(\d+)/comments$", sub)
            if m_cm and method == "POST":
                num = int(m_cm.group(1))
                text = str((body or {}).get("body", ""))
                with state.lock:
                    ev = {
                        "id": state.alloc_id(),
                        "type": "comment",
                        "body": text,
                        "user": state.user_alice,
                        "created_at": "2026-04-15T12:15:00Z",
                    }
                    state.timelines.setdefault((repo_path, num), []).append(ev)
                    if num in state.prs.get(repo_path, {}):
                        state.prs[repo_path][num]["comments"] += 1
                    if num in state.issues.get(repo_path, {}):
                        state.issues[repo_path][num]["comments"] += 1
                self._send_json(201, ev)
                return

            # Forgejo Actions: /actions/runs (v16+ only; 404 when major < 16!)
            if sub == "/actions/runs" and method == "GET":
                with state.lock:
                    if state.major_version() < 16:
                        self._send_json(404, {"message": "Not Found"})
                        return
                    runs = copy.deepcopy(state.runs.get(repo_path, []))
                gitea = state.flavor == "gitea"
                known = GITEA_STATUS_FILTERS if gitea else FORGEJO_STATUS_FILTERS
                st_f = set()
                for s in raw_qs.get("status", []):
                    if s not in known:
                        with state.lock:
                            state.refused_status_filters += 1
                        word = "invalid status" if gitea else "unknown status:"
                        self._send_json(400, {"message": f"{word} {s}"})
                        return
                    st_f |= known[s]
                ev_f = query.get("event", "").lower()
                # Each server ignores the other's name for the ref filter.
                if gitea:
                    ref_f = f"refs/heads/{query['branch']}".lower() if query.get("branch") else ""
                else:
                    ref_f = query.get("ref", "").lower()
                sha_f = query.get("head_sha", "").lower()
                if state.push_on_read and state.pr_101_reads >= state.push_on_read:
                    if sha_f == "aaaa1010" * 5:
                        state.outdated_run_queries += 1
                out = []
                for r in runs:
                    if st_f and r["status"] not in st_f:
                        continue
                    if ev_f and r["event"].lower() != ev_f:
                        continue
                    if ref_f:
                        short_ref = ref_f.removeprefix("refs/heads/")
                        if r["head_branch"].lower() != short_ref:
                            continue
                    if sha_f and r["commit_sha"].lower() != sha_f:
                        continue
                    out.append(gitea_run(r) if gitea else r)
                self._send_json(200, {"total_count": len(out), "workflow_runs": out})
                return

            # Forgejo Actions legacy fallback: /actions/tasks
            if sub == "/actions/tasks" and method == "GET":
                with state.lock:
                    runs = copy.deepcopy(state.runs.get(repo_path, []))
                st_f = query.get("status", "").lower()
                out = [r for r in runs if not st_f or r["status"].lower() == st_f]
                self._send_json(200, {"total_count": len(out), "workflow_runs": out})
                return

            # Single run GET
            m_run = re.match(r"^/actions/runs/(\d+)$", sub)
            if m_run and method == "GET":
                rid = int(m_run.group(1))
                with state.lock:
                    for r in state.runs.get(repo_path, []):
                        if r["id"] == rid:
                            self._send_json(200, gitea_run(r) if state.flavor == "gitea" else copy.deepcopy(r))
                            return
                self._send_json(404, {"message": "Run not found"})
                return

            # Run jobs GET
            m_rjobs = re.match(r"^/actions/runs/(\d+)/jobs$", sub)
            if m_rjobs and method == "GET":
                rid = int(m_rjobs.group(1))
                with state.lock:
                    jobs = copy.deepcopy(state.run_jobs.get(rid, []))
                if state.flavor == "gitea":
                    limit = min(int(query.get("limit", 50)), 50)
                    start = (int(query.get("page", 1)) - 1) * limit
                    page = [gitea_job(j) for j in jobs[start : start + limit]]
                    self._send_json(200, {"total_count": len(jobs), "jobs": page}, {"X-Total-Count": str(len(jobs))})
                    return
                # Forgejo answers with a bare array of all jobs, whatever the page.
                self._send_json(200, jobs)
                return

            # Run rerun / cancel
            m_ract = re.match(r"^/actions/runs/(\d+)/(rerun|cancel)$", sub)
            if m_ract and method == "POST":
                rid = int(m_ract.group(1))
                act = m_ract.group(2)
                with state.lock:
                    for r in state.runs.get(repo_path, []):
                        if r["id"] == rid:
                            r["status"] = "cancelled" if act == "cancel" else "running"
                            self._send_json(204, {})
                            return
                self._send_json(404, {"message": "Run not found"})
                return

            # Job log streaming (>17 MiB on job 9202!)
            m_jlog = re.match(r"^/actions/jobs/(\d+)/logs$", sub)
            if m_jlog and method == "GET":
                jid = int(m_jlog.group(1))
                if jid == 9202:
                    trailer = b"\x1b[31mERROR: stress assertion failed\x1b[0m\nTAIL_MARKER_END_17MB\n"
                    chunk = (b"0123456789abcdef" * 4095 + b"0123456789abcde\n")  # 64 KiB
                    body_len = HUGE_LOG_SIZE
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(body_len))
                    self.end_headers()
                    rem = body_len - len(trailer)
                    while rem > 0:
                        part = chunk if rem >= len(chunk) else chunk[:rem]
                        self.wfile.write(part)
                        rem -= len(part)
                    self.wfile.write(trailer)
                    return
                with state.lock:
                    txt = state.job_logs.get(jid)
                if txt is None:
                    self._send_text(404, "Not Found")
                    return
                self._send_text(200, txt)
                return

            # Job rerun
            m_jrerun = re.match(r"^/actions/jobs/(\d+)/rerun$", sub)
            if m_jrerun and method == "POST":
                self._send_json(204, {})
                return

            # Workflow dispatch
            m_disp = re.match(r"^/actions/workflows/([^/]+)/dispatches$", sub)
            if m_disp and method == "POST":
                wf = unquote(m_disp.group(1))
                ref = str((body or {}).get("ref", "main"))
                with state.lock:
                    new_run = {
                        "id": 8503,
                        "run_number": 53,
                        "workflow_id": wf,
                        "title": f"Dispatched {wf}",
                        "status": "running",
                        "event": "workflow_dispatch",
                        "prettyref": ref,
                        "head_branch": ref,
                        "commit_sha": "ffff8503ffff8503ffff8503ffff8503ffff8503",
                        "actor": state.user_alice,
                        "duration": 0,
                        "created_at": "2026-04-15T12:50:00Z",
                        "updated_at": "2026-04-15T12:50:00Z",
                        "html_url": f"https://forgejo.mock.local/{repo_path}/actions/runs/8503",
                    }
                    state.runs.setdefault(repo_path, []).insert(0, new_run)
                    state.run_jobs[8503] = [
                        {"id": 9509, "name": "dispatched-job", "status": "running", "runs_on": ["ubuntu-latest"], "needs": []}
                    ]
                    state.job_logs[9509] = "Dispatched workflow running...\n"
                self._send_json(201, new_run)
                return

            self._send_json(404, {"message": f"Unhandled mock route: {method} {api}"})

        def do_GET(self):
            self._dispatch("GET")

        def do_POST(self):
            self._dispatch("POST")

        def do_PATCH(self):
            self._dispatch("PATCH")

        def do_PUT(self):
            self._dispatch("PUT")

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--token", required=True)
    parser.add_argument("--token-file", default=None)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--version", default="17.0.3")
    parser.add_argument("--flavor", choices=("forgejo", "gitea"), default="forgejo")
    parser.add_argument("--push-on-read", type=int, default=0, help="read of pull request 101 that finds a new commit")
    parser.add_argument(
        "--edit-on-read", type=int, default=0, help="read of pull request 101 that finds an edited comment and a resolved thread"
    )
    parser.add_argument("--fail-once", default="", help="repository route whose first request gets a 500")
    args = parser.parse_args()

    state = MockState(args.token, args.token_file, args.version, args.flavor, args.push_on_read, args.fail_once, args.edit_on_read)
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    port = server.server_address[1]
    state.seed(port)

    with open(args.port_file, "w", encoding="utf-8") as fh:
        fh.write(f"{port}\n")

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
