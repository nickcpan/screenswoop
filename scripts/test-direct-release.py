# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0

import os
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

import direct_release as release


class DirectReleaseTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, GITHUB_REF="refs/heads/main", GITHUB_REF_PROTECTED="true",
                         GITHUB_EVENT_NAME="workflow_dispatch",
                         GITHUB_REPOSITORY="owner/repo", GITHUB_SHA="a" * 40, GITHUB_RUN_ID="123",
                         GITHUB_RUN_ATTEMPT="2", VERSION="0.0.10", MODE="Publish")
        env.start()
        self.addCleanup(env.stop)
        gh = patch.object(release, "gh", return_value="")
        self.gh = gh.start()
        self.addCleanup(gh.stop)
        files = patch.object(Path, "is_file", return_value=True)
        self.files = files.start()
        self.addCleanup(files.stop)

    def test_rejects_invalid_requests_before_api_calls(self):
        for key, value in [("GITHUB_REF", "refs/heads/topic"), ("GITHUB_REF", "refs/tags/main"),
                           ("GITHUB_REF_PROTECTED", "false"), ("GITHUB_EVENT_NAME", "push"), ("MODE", "publish"),
                           ("VERSION", "0.1"), ("VERSION", "01.0.0"), ("VERSION", "v1.0.0"),
                           ("VERSION", "0.1.0\n"), ("VERSION", "9223372036854775808.0.0")]:
            with self.subTest(key=key, value=value), patch.dict(os.environ, {key: value}), self.assertRaises(SystemExit):
                release.check()
        self.gh.assert_not_called()

    def test_blocks_duplicate_tag_or_newer_release(self):
        for tags, releases in [("v0.0.10", ""), ("", "v0.1.0"), ("v0.0.11", "v0.0.9")]:
            self.gh.side_effect = [tags, releases]
            with self.assertRaises(SystemExit):
                release.check()

    def test_preview_does_not_reserve_version_or_change_latest(self):
        os.environ["MODE"] = "Draft"
        release.create(*release.check())
        self.assertEqual(self.gh.call_count, 3)
        args = self.gh.call_args.args
        self.assertEqual(args[:5], ("release", "create", "preview-123-2", "--target", "a" * 40))
        for flag in ("--draft", "--prerelease", "--latest=false"):
            self.assertIn(flag, args)

    def test_publish_tags_exact_sha_and_uploads_all_assets(self):
        self.gh.side_effect = ["v0.0.9", "preview-123-1", "", "url"]
        release.create(*release.check())
        tag, publish = self.gh.call_args_list[-2:]
        self.assertEqual(tag.args, ("api", "--method", "POST", "repos/owner/repo/git/refs",
                                    "-f", "ref=refs/tags/v0.0.10", "-f", "sha=" + "a" * 40))
        self.assertEqual(publish.args[:4], ("release", "create", "v0.0.10", "--verify-tag"))
        self.assertIn("--latest", publish.args)
        self.assertEqual(publish.args[-7:-2], ("ScreenSwoop-0.0.10.dmg", "ScreenSwoop-0.0.10.dmg.sha256",
                                              "ScreenSwoop-0.0.10.pkg", "ScreenSwoop-0.0.10.pkg.sha256",
                                              "ScreenSwoop-update.json"))

    def test_missing_asset_does_not_create_tag(self):
        self.files.return_value = False
        with self.assertRaises(SystemExit):
            release.create(*release.check())
        self.assertEqual(self.gh.call_count, 2)

    def test_concurrent_tag_creation_stops_publication(self):
        self.gh.side_effect = ["", "", subprocess.CalledProcessError(1, "gh")]
        with self.assertRaises(subprocess.CalledProcessError):
            release.create(*release.check())
        self.assertEqual(self.gh.call_count, 3)


if __name__ == "__main__":
    unittest.main()
