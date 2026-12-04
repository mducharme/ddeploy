"""Tests for hook/hookparse.py — git URL canonicalization across forges.

    python3 -m unittest tests/test_hookparse.py
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "hook"))

from hookparse import canonicalize_git_url  # noqa: E402


class CanonicalizeGitUrl(unittest.TestCase):
    def test_bitbucket_ssh_hosts_are_the_same_repo(self):
        want = "bitbucket.org/workspace/repo"
        for url in (
            "git@bitbucket.org:workspace/repo.git",
            "git@ssh.bitbucket.org:workspace/repo.git",
            "ssh://git@ssh.bitbucket.org/workspace/repo.git",
            "ssh://git@altssh.bitbucket.org:443/workspace/repo.git",
            "https://bitbucket.org/workspace/repo.git",
            "https://bitbucket.org/workspace/repo",
        ):
            self.assertEqual(canonicalize_git_url(url), want, url)

    def test_other_forges_unchanged(self):
        self.assertEqual(
            canonicalize_git_url("git@github.com:org/repo.git"),
            "github.com/org/repo",
        )
        self.assertEqual(
            canonicalize_git_url("https://gitlab.com/org/repo.git"),
            "gitlab.com/org/repo",
        )

    def test_empty(self):
        self.assertEqual(canonicalize_git_url(""), "")


if __name__ == "__main__":
    unittest.main()
