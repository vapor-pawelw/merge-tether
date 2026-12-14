#!/usr/bin/env python3
"""Stage the verified macOS release in a checkout of the Homebrew tap."""

import json
from pathlib import Path
import re
import sys


def update_cask(template, tap, version, digest, url):
    cask = tap / "Casks/mergetether.rb"
    version_pattern = r'^  version "([0-9]+\.[0-9]+\.[0-9]+)"$'
    for existing in (cask, tap / "Casks/gitlab-todos.rb"):
        if existing.exists():
            match = re.search(version_pattern, existing.read_text(), re.MULTILINE)
            if not match:
                sys.exit(f"Could not determine the current version in {existing.name}.")
            if tuple(map(int, match[1].split("."))) > tuple(map(int, version.split("."))):
                sys.exit(f"{existing.name} already points to newer version {match[1]}.")

    source = template.read_text()
    for name, value in (("version", version), ("sha256", digest), ("url", url)):
        source, count = re.subn(rf'^  {name} ".*".*$', lambda _: f'  {name} "{value}"', source, flags=re.MULTILINE)
        if count != 1:
            sys.exit(f"Expected exactly one {name} field in the cask template.")

    aliases = tap / "cask_renames.json"
    renames = json.loads(aliases.read_text()) if aliases.exists() else {}
    for token, target in renames.items():
        if target == "gitlab-todos":
            renames[token] = "mergetether"
    renames["gitlab-todos"] = "mergetether"

    cask.parent.mkdir(parents=True, exist_ok=True)
    cask.write_text(source)
    aliases.write_text(json.dumps(renames, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    template, tap, version, digest, url = sys.argv[1:]
    update_cask(Path(template), Path(tap), version, digest, url)
