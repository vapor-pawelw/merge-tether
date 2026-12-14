#!/usr/bin/env bash
# Prepare and publish a macOS release, then update its Homebrew cask.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/publish-release.sh"

usage() {
  echo "Usage: $0 --version X.Y.Z [--ad-hoc] --yes"
  echo "Use --ad-hoc to publish this version without Apple notarization."
}

fail() {
  echo "$*" >&2
  exit 1
}

check_distribution_configuration() {
  local source_repo="$1" tag="$2" ad_hoc="$3" variables secrets name
  local required_variables=(MERGETETHER_SPARKLE_PUBLIC_KEY)
  local required_secrets=(MERGETETHER_SPARKLE_PRIVATE_KEY)

  variables="$(gh variable list --repo "$source_repo" --json name,value --jq \
    '.[] | select(.value != "") | if .name == "MERGETETHER_MACOS_AD_HOC_TAG" then "\(.name)=\(.value)" else .name end')"
  secrets="$(gh secret list --repo "$source_repo" --json name --jq '.[].name')"

  if [[ "$ad_hoc" == false ]]; then
    if grep -Fqx "MERGETETHER_MACOS_AD_HOC_TAG=$tag" <<<"$variables"; then
      fail "GitHub is configured to build $tag ad hoc. Pass --ad-hoc or clear MERGETETHER_MACOS_AD_HOC_TAG before releasing."
    fi
    required_variables+=(APPLE_TEAM_ID MACOS_RELEASE_IDENTITY)
    required_secrets+=(APPLE_CERTIFICATES_P12_BASE64 APPLE_CERTIFICATES_PASSWORD NOTARY_API_PRIVATE_KEY NOTARY_KEY_ID NOTARY_ISSUER_ID)
  fi
  for name in "${required_variables[@]}"; do
    grep -Fqx "$name" <<<"$variables" || fail "Missing GitHub repository variable: $name."
  done
  for name in "${required_secrets[@]}"; do
    grep -Fqx "$name" <<<"$secrets" || fail "Missing GitHub Actions secret: $name."
  done
}

prepare_main() {
  local version="$1" head
  git fetch --quiet --no-tags origin refs/heads/main
  git merge-base --is-ancestor FETCH_HEAD HEAD || fail "Local main must contain the current origin/main before releasing."
  if ! has_meaningful_changelog_notes <(extract_unreleased_notes "$CHANGELOG_FILE"); then
    fail "Add release notes under '## Unreleased' in ${CHANGELOG_FILE} before releasing."
  fi

  bash "$SCRIPT_DIR/sync-version-from-tag.sh" "v$version"
  if ! git diff --quiet -- Project.swift; then
    git commit -m "Set version to $version" -- Project.swift
  fi
  head="$(git rev-parse HEAD)"
  if ! has_full_verification "$head" >/dev/null; then
    require_cmd mise
    mise exec -- tuist generate --no-open
  fi
  require_full_verification "$head"
  [[ "$(git rev-parse HEAD)" == "$head" && -z "$(git status --porcelain)" ]] \
    || fail "Local main changed during verification. Run the release command again from a clean checkout."
  git push origin HEAD:refs/heads/main
}

update_homebrew() (
  local release_repo="$1" tag="$2" version="$3" tap_repo="$4" scratch digest remote_tag
  local tap_git=(git -c credential.helper= -c 'credential.helper=!gh auth git-credential')
  scratch="$(mktemp -d)"
  trap 'status=$?; rm -rf "$scratch"; if [[ $status -ne 0 ]]; then
    echo "The GitHub release exists. Run the same command again to resume the Homebrew update for $tag." >&2
  fi' EXIT

  echo "Checking the published DMG for Homebrew..."
  gh release download "$tag" --repo "$release_repo" --dir "$scratch" \
    --pattern MergeTether.dmg --pattern release-manifest.json
  digest="$(python3 - "$scratch" "$version" <<'PYTHON'
import hashlib
import json
from pathlib import Path
import sys

directory, version = Path(sys.argv[1]), sys.argv[2]
manifest = json.loads((directory / 'release-manifest.json').read_text())
expected = [item['sha256'] for item in manifest['artifacts'] if item['name'] == 'MergeTether.dmg']
sha256 = hashlib.sha256()
with (directory / 'MergeTether.dmg').open('rb') as image:
    for chunk in iter(lambda: image.read(1024 * 1024), b''):
        sha256.update(chunk)
digest = sha256.hexdigest()
if manifest.get('version') != version or manifest.get('distributable') is not True or expected != [digest]:
    sys.exit('Published MergeTether.dmg does not match the SHA-256 in the release manifest.')
print(digest)
PYTHON
)"

  remote_tag="$(git ls-remote --tags --refs origin "refs/tags/$tag")"
  [[ -n "$remote_tag" ]] || fail "Could not read the published tag $tag from origin."
  git fetch --quiet --no-tags origin "refs/tags/$tag"
  git show "${remote_tag%%[[:space:]]*}:dist/homebrew/mergetether.rb" > "$scratch/mergetether.rb"
  GIT_TERMINAL_PROMPT=0 "${tap_git[@]}" clone --quiet --branch main \
    "https://github.com/$tap_repo.git" "$scratch/tap"
  python3 "$SCRIPT_DIR/update-homebrew-cask.py" "$scratch/mergetether.rb" "$scratch/tap" \
    "$version" "$digest" "https://github.com/$release_repo/releases/download/$tag/MergeTether.dmg"
  cd "$scratch/tap"
  git rm --ignore-unmatch Casks/gitlab-todos.rb
  git add Casks/mergetether.rb cask_renames.json
  if ! git diff --cached --quiet; then
    git commit -m "Update mergetether to $version"
    GIT_TERMINAL_PROMPT=0 "${tap_git[@]}" push origin HEAD:refs/heads/main
  fi
  echo "Homebrew cask: https://github.com/$tap_repo/blob/main/Casks/mergetether.rb"
)

release() {
  local version="" ad_hoc=false confirmed=false tag source_repo release_repo tap_repo remote_tag
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version) [[ $# -ge 2 ]] || fail "Missing value for --version."; version="${2#v}"; shift 2 ;;
      --ad-hoc) ad_hoc=true; shift ;;
      --yes|-y) confirmed=true; shift ;;
      --help|-h) usage; return 0 ;;
      *) fail "Unknown argument: $1. Use --help." ;;
    esac
  done
  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$confirmed" != true ]]; then
    usage >&2
    exit 1
  fi

  cd "$REPO_ROOT"
  require_cmd gh
  require_cmd git
  require_cmd python3
  [[ "$(git branch --show-current)" == main ]] || fail "Run the release command from main."
  [[ -z "$(git status --porcelain)" ]] || fail "The release command requires a clean working tree."
  gh auth status --hostname github.com >/dev/null 2>&1 || fail "Authenticate GitHub CLI with github.com before releasing."
  source_repo="$(infer_owner_repo)" || fail "Could not infer a GitHub repository from origin."
  source_repo="$(normalize_owner_repo "$source_repo")"
  release_repo="${MERGETETHER_RELEASE_REPO:-$source_repo}"
  tap_repo="${MERGETETHER_HOMEBREW_TAP_REPO:-}"
  if [[ -z "$tap_repo" && "$source_repo" == "$DEFAULT_RELEASE_REPO" && "$release_repo" == "$DEFAULT_RELEASE_REPO" ]]; then
    tap_repo="vapor-pawelw/homebrew-tap"
  fi
  [[ "$release_repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ && "$tap_repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] \
    || fail "Configure a valid release repository and MERGETETHER_HOMEBREW_TAP_REPO for Homebrew."

  tag="v$version"
  remote_tag="$(git ls-remote --tags --refs origin "refs/tags/$tag")"
  if [[ -n "$remote_tag" ]]; then
    echo "Tag $tag already exists on origin. Checking its release before resuming the Homebrew update."
    verify_release_workflow "$source_repo" "$release_repo" "$tag" "$version"
  else
    if git show-ref --verify --quiet "refs/tags/$tag"; then
      fail "Tag $tag already exists locally. Inspect it before releasing."
    fi
    check_distribution_configuration "$source_repo" "$tag" "$ad_hoc"
    prepare_main "$version"
    if [[ "$ad_hoc" == true ]]; then
      gh variable set MERGETETHER_MACOS_AD_HOC_TAG --repo "$source_repo" --body "$tag"
    fi
    MERGETETHER_RELEASE_REPO="$release_repo" MERGETETHER_HOMEBREW_TAP_REPO= \
      bash "$SCRIPT_DIR/publish-release.sh" --version "$version" --yes
  fi
  update_homebrew "$release_repo" "$tag" "$version" "$tap_repo"
}

release "$@"
