# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Check the jj reference in local repositories. Never send a push."""

import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

REFERENCE = Path(__file__).with_name("jj-cheatsheet.md").read_text()


class Examples(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.root),
            "JJ_USER": "Example",
            "JJ_EMAIL": "example@example.invalid",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
        }
        self.repo = self.root
        self.jj("git", "init", "--colocate", "work")
        self.jj("git", "init", "--colocate", "origin")
        self.repo = self.root / "work"
        self.jj("git", "remote", "add", "origin", str(self.root / "origin"))
        (self.repo / "notes").write_text("first\n")

    def jj(self, *args: str) -> str:
        result = subprocess.run(
            ["jj", *args],
            cwd=self.repo,
            env=self.env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, f"{args}\n{result.stderr}")
        return result.stdout

    def test_first_push(self) -> None:
        example = REFERENCE.split("## Preview the first push\n", 1)[1].split("```", 2)[
            1
        ]
        commands = [
            shlex.split(line, comments=True)
            for line in example.splitlines()[1:]
            if line.startswith("jj ")
        ]
        self.assertTrue(any(cmd[1:3] == ["git", "push"] for cmd in commands))
        for command in commands:
            self.assertIn(command[1], {"commit", "bookmark", "git"})
            if command[1] == "git":
                self.assertEqual(command[2], "push")
                self.assertIn("--dry-run", command)
                self.assertIn("feature", command)
            self.jj(*command[1:])
        self.assertEqual(
            self.jj("file", "show", "--revision", "feature", "notes"), "first\n"
        )
        self.assertTrue(
            self.jj(
                "log",
                "--revisions",
                "feature & @- ~ empty()",
                "--no-graph",
                "--template",
                "commit_id",
            )
        )
        self.assertFalse(
            self.jj(
                "log",
                "--revisions",
                "remote_bookmarks()",
                "--no-graph",
                "--template",
                "commit_id",
            )
        )

    def test_revsets(self) -> None:
        table = REFERENCE.split("### Functions\n", 1)[1].strip().split("\n\n", 1)[0]
        queries = re.findall(r"^\| `([^`]+)`", table, re.MULTILINE)
        self.assertIn("working_copies()", queries)
        for query in queries:
            with self.subTest(revset=query):
                self.jj(
                    "log",
                    "--revisions",
                    query.replace(r"\|", "|"),
                    "--no-graph",
                    "--template",
                    "commit_id",
                )

    def test_workspace_identity(self) -> None:
        self.jj("workspace", "add", "--revision", "@-", "--name", "other", "../other")
        for name, folder in [("default", "work"), ("other", "other")]:
            self.repo = self.root / folder
            template = "if(current_workspace, name)"
            self.assertEqual(self.jj("workspace", "list", "--template", template), name)


if __name__ == "__main__":
    unittest.main()
