#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
repo="drusellers/dtools"
tap="drusellers/tap"
formula="Formula/dtools.rb"

die() { echo "$*" >&2; exit 1; }

tag=""
open_pr=false
while (( $# )); do
  case "$1" in
    --pr) open_pr=true ;;
    -h|--help)
      echo "Usage: mise run update-dtools [TAG] [--pr]"
      exit 0
      ;;
    -*) die "Unknown option: $1 (see --help)" ;;
    *) [[ -z "$tag" ]] || die "Provide at most one release tag"; tag="$1" ;;
  esac
  shift
done

git diff --quiet HEAD -- "$formula" || die "Commit or set aside changes to $formula first."
if $open_pr && [[ -n "$(git status --porcelain)" ]]; then
  die "Start from a clean checkout of the tap's main branch to open a PR."
fi

export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
export HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1

if [[ -z "$tag" ]]; then
  tag="$(gh release view --repo "$repo" --json tagName --jq .tagName)"
elif [[ "$tag" != v* ]]; then
  tag="v$tag"
fi
[[ "$tag" =~ ^v[0-9][a-zA-Z0-9._-]*$ ]] || die "Invalid release tag: $tag"
version="${tag#v}"
asset="dtools-$tag.tar.gz"
url="https://github.com/$repo/releases/download/$tag/$asset"

tmp="$(mktemp -d)"
restore=""
cleanup() {
  if [[ -n "$restore" ]] && ! cp -p "$tmp/original.rb" "$restore"; then
    echo "Could not restore $restore; backup is at $tmp/original.rb" >&2
    return 1
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

gh release download "$tag" --repo "$repo" \
  --pattern "$asset" --pattern "$asset.sha256" --dir "$tmp"
sha256="$(shasum -a 256 "$tmp/$asset")"
sha256="${sha256%% *}"
expected="$(awk 'NR == 1 { print $1 }' "$tmp/$asset.sha256")"
[[ "$sha256" == "$expected" ]] || die "SHA-256 mismatch for $asset"

ruby - "$formula" "$url" "$version" "$sha256" <<'RUBY'
path, url, version, sha256 = ARGV
text = File.read(path)

{ "url" => url, "version" => version, "sha256" => sha256 }.each do |field, value|
  pattern = /^  #{field} ".*"$/
  abort "Expected one #{field} in #{path}" unless text.scan(pattern).size == 1

  text.sub!(pattern) { %(  #{field} "#{value}") }
end

File.write(path, text)
RUBY

git --no-pager diff -- "$formula"
ruby -c "$formula"
brew style "$formula"

# Named brew commands load the installed tap, not this working directory.
tap_dir="$(brew --repo "$tap")"
if [[ ! -d "$tap_dir" ]]; then
  brew tap "$tap" "$PWD"
fi
tap_formula="$tap_dir/$formula"
if [[ ! "$formula" -ef "$tap_formula" ]]; then
  [[ -f "$tap_formula" && ! -L "$tap_formula" ]] || die "Expected a regular formula at $tap_formula"
  if ! cmp -s "$formula" "$tap_formula"; then
    git -C "$tap_dir" diff --quiet HEAD -- "$formula" || die "Installed tap has local edits to $formula."
    cp -p "$tap_formula" "$tmp/original.rb"
    restore="$tap_formula"
    cp "$formula" "$tap_formula"
  fi
fi

brew audit --strict --formula "$tap/dtools"
brew install "$tap/dtools"
brew test "$tap/dtools"

# Restore the installed tap before doing anything with branches or remotes.
cleanup
trap - EXIT

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'tag=%s\nversion=%s\nsha256=%s\n' "$tag" "$version" "$sha256" >> "$GITHUB_OUTPUT"
fi

if $open_pr; then
  if git diff --quiet HEAD -- "$formula"; then
    echo "Formula is already at $tag; no PR needed."
    exit 0
  fi
  branch="update-dtools-$version"
  title="Update dtools to $version"
  git switch -c "$branch"
  git commit --only -m "$title" -- "$formula"
  git push --set-upstream origin "$branch"
  gh pr create --repo drusellers/homebrew-tap --base main --head "$branch" \
    --title "$title" --body "Updates dtools to $tag.

Release: https://github.com/$repo/releases/tag/$tag
SHA-256: \`$sha256\`"
fi
