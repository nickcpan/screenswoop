# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0

import base64
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import direct_release as release


@unittest.skipUnless(sys.platform == "darwin", "Uses the macOS base64 and plutil commands")
class DirectSigningTests(unittest.TestCase):
    def sign(self, application="app", installer="installer", password="installer-pass"):
        # Run the real setup with fake identities. None of these shell functions
        # opens a keychain, invokes Apple's notary service or builds an artifact.
        harness = r"""
security() {
  case "$1" in
    import)
      case "$(< "$2"):$6" in
        app:app-pass) ;;
        combined:app-pass|installer:installer-pass) has_installer=true ;;
        *) return 1 ;;
      esac ;;
    cms) cat "$4" ;;
    find-identity)
      [[ "$5" == "$NOTARY_KEYCHAIN" ]]
      echo '  1) ABC "Developer ID Application: Other (OTHERTEAM1)"'
      echo '  2) DEF "Developer ID Installer: Other (OTHERTEAM1)"'
      echo '  3) GHI "Developer ID Application: Test (RIGHTTEAM1)"'
      if [[ "$4" == basic && "$has_installer" == true ]]; then
        echo '  4) JKL "Developer ID Installer: Test (RIGHTTEAM1)"'
      fi ;;
  esac
}
xcrun() { echo 'notary setup'; }
make() {
  [[ "$1" == notarize-direct && "$UNIVERSAL" == 1 ]]
  [[ "$CODESIGN_IDENTITY" == 'Developer ID Application: Test (RIGHTTEAM1)' ]]
  [[ "$INSTALLER_IDENTITY" == 'Developer ID Installer: Test (RIGHTTEAM1)' ]]
  [[ -z "${DEVELOPER_ID_INSTALLER_P12_PASSWORD:-}${DEVELOPER_ID_INSTALLER_P12_BASE64:-}" ]]
  echo 'built'
}
has_installer=false
source "$1"
"""
        with tempfile.TemporaryDirectory() as temp:
            profile = plistlib.dumps({"TeamIdentifier": ["RIGHTTEAM1"]})
            env = dict(PATH="/usr/bin:/bin", RUNNER_TEMP=temp, GITHUB_ACTIONS="true", CI_RUNNER_TYPE="github-hosted",
                       DEVELOPER_ID_P12_BASE64=base64.b64encode(application.encode()).decode(),
                       DEVELOPER_ID_P12_PASSWORD="app-pass",
                       DEVELOPER_ID_INSTALLER_P12_BASE64=base64.b64encode(installer.encode()).decode(),
                       DEVELOPER_ID_INSTALLER_P12_PASSWORD=password, DIRECT_PROFILE_BASE64=base64.b64encode(profile).decode(),
                       ASC_PRIVATE_KEY_BASE64="dGVzdA==", ASC_KEY_ID="key", ASC_ISSUER_ID="issuer")
            script = Path(__file__).with_name("ci-notarize.sh")
            result = subprocess.run(["/bin/bash", "-c", harness, "test", script], env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(list(Path(temp).iterdir()), [])
            return result

    def test_combined_and_separate_signing_identities(self):
        for result in (self.sign(), self.sign("combined", "", "")):
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("built", result.stdout)

    def test_incomplete_exports_and_wrong_installer_team_stop_before_notarization(self):
        for installer, password, expected in [("", "installer-pass", "DEVELOPER_ID_INSTALLER_P12_BASE64"),
                                               ("installer", "", "DEVELOPER_ID_INSTALLER_P12_PASSWORD"),
                                               ("", "", "Missing Developer ID Installer")]:
            result = self.sign(installer=installer, password=password)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stdout)
            self.assertNotIn("notary setup", result.stdout)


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
        self.assertEqual(tuple(asset for asset in publish.args if asset.endswith((".dmg", ".pkg", ".sha256", ".json"))),
                         ("ScreenSwoop-0.0.10.dmg", "ScreenSwoop-0.0.10.dmg.sha256", "ScreenSwoop-update.json"))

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
