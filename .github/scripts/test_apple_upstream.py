import hashlib
import json
import runpy
import unittest
from pathlib import Path
from unittest.mock import patch


upstream = runpy.run_path(str(Path(__file__).with_name("apple-upstream.py")))
summary = upstream["summary"]
validate_review = upstream["validate_review"]
DIGEST = "a" * 64


class PublicSummaryTests(unittest.TestCase):
    def test_help_and_news_changes_never_create_a_catalog_pr_or_copy_source_text(self):
        report = {
            "provenance": "official_https_downloads",
            "specificationSHA256": DIGEST,
            "candidateVersion": "4.6.1\nRAW_VERSION",
            "specChanged": False,
            "helpChanged": True,
            "releaseEntry": "RAW_RELEASE_NOTE",
            "diff": {"added": ["RAW_OPERATION"], "removed": [], "changed": [], "changedSchemas": []},
            "affectedWorkflows": ["PRIVATE_REVIEW"],
        }
        body, digest = summary(report, hashlib.sha256(b"previous note").hexdigest())
        self.assertEqual(digest, "")
        self.assertIn("Latest API release note differs from the public baseline: yes", body)
        self.assertIn("Operations added / removed / changed: 1 / 0 / 0", body)
        self.assertNotIn("RAW_", body)
        self.assertNotIn("PRIVATE_REVIEW", body)
        report.update(specChanged=True, candidateVersion="4.7.0")
        body, digest = summary(report, hashlib.sha256(b"RAW_RELEASE_NOTE").hexdigest())
        self.assertEqual(digest, DIGEST)
        self.assertIn("OpenAPI version: 4.7.0", body)
        self.assertIn("Latest API release note differs from the public baseline: no", body)

    def test_unexpected_files_are_rejected_even_if_the_lock_matches(self):
        files = sorted(upstream["REQUIRED_FILES"])
        lock = json.dumps({"specSHA256": DIGEST})
        with patch.dict(validate_review.__globals__, {"git": lambda *args: "\0".join(files) + "\0" if args[0] == "diff" else lock}):
            validate_review(DIGEST, None)
            for path in ("Vendor/apple-upstream-review.json", "openapi.json", "help.html", "releases.rss"):
                files.append(path)
                with self.assertRaises(ValueError):
                    validate_review(DIGEST, None)
                files.pop()
