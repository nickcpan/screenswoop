# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0

"""Check a Direct release request, then publish only the verified build."""
import os
import re
import subprocess
import sys
from pathlib import Path

VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def check():
    if (os.environ["GITHUB_REF"] != "refs/heads/main"
            or os.environ.get("GITHUB_REF_PROTECTED") != "true"
            or os.environ["GITHUB_EVENT_NAME"] != "workflow_dispatch"):
        raise SystemExit("Run Release Direct manually on protected main.")
    version = os.environ["VERSION"]
    mode = os.environ["MODE"]
    if mode not in ("Draft", "Publish") or not VERSION.fullmatch(version):
        raise SystemExit("Choose Draft or Publish and enter MAJOR.MINOR.PATCH without a v prefix or leading zeros.")
    requested = tuple(map(int, version.split(".")))
    if max(requested) > 2**63 - 1:
        raise SystemExit("Version exceeds the Direct updater's integer range.")

    repo = os.environ["GITHUB_REPOSITORY"]
    tags = gh("api", "--paginate", f"repos/{repo}/tags?per_page=100", "--jq", ".[].name")
    releases = gh("api", "--paginate", f"repos/{repo}/releases?per_page=100", "--jq", ".[].tag_name")
    for tag in (tags + "\n" + releases).splitlines():
        if tag.startswith("v") and VERSION.fullmatch(tag[1:]) and tuple(map(int, tag[1:].split("."))) >= requested:
            raise SystemExit(f"Choose a version newer than {tag}.")
    return repo, version, mode


def create(repo, version, mode):
    sha = os.environ["GITHUB_SHA"]
    dmg = f"ScreenSwoop-{version}.dmg"
    pkg = f"ScreenSwoop-{version}.pkg"
    files = [dmg, dmg + ".sha256", pkg, pkg + ".sha256", "ScreenSwoop-update.json"]
    if not all(Path(file).is_file() for file in files):
        raise SystemExit("Missing Direct release files.")
    if mode == "Draft":
        tag = f"preview-{os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}"
        options = ["--target", sha, "--draft", "--prerelease", "--latest=false",
                   "--title", f"ScreenSwoop Direct test {version}",
                   "--notes", f"Unpublished signing and notarization test for {sha}."]
    else:
        tag = f"v{version}"
        # Create once at the tested SHA. A concurrent tag creation must fail, never redirect the release.
        gh("api", "--method", "POST", f"repos/{repo}/git/refs", "-f", f"ref=refs/tags/{tag}", "-f", f"sha={sha}")
        options = ["--verify-tag", "--generate-notes", "--latest", "--title", f"ScreenSwoop {version}"]
    print(gh("release", "create", tag, *options, *files, "--repo", repo))


if __name__ == "__main__":
    if sys.argv[1:] == ["check"]:
        check()
    elif sys.argv[1:] == ["create"]:
        create(*check())
    else:
        raise SystemExit("Expected check or create.")
