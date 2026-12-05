#!/bin/sh
# Refresh the tap from the signed disk images of a published release.
set -eu

if [ "$#" -ne 2 ]; then
  echo "usage: scripts/update-homebrew.sh <version> <owner/repo>" >&2
  exit 1
fi
version="$1"
repo="$2"
case "$version" in *[!0-9.]* ) echo "expected a version such as 1.2.0" >&2; exit 1 ;; esac
case "$repo" in *[!A-Za-z0-9_./-]* ) echo "expected a GitHub repository in owner/repo form" >&2; exit 1 ;; esac
if ! printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "expected a version such as 1.2.0" >&2
  exit 1
fi
if ! printf '%s\n' "$repo" | grep -Eq '^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$'; then
  echo "expected a GitHub repository in owner/repo form" >&2
  exit 1
fi
root="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

gh release download "v$version" --repo "$repo" --dir "$tmp" \
  --pattern "lidelle-$version-arm64.dmg" --pattern "lidelle-$version-amd64.dmg"
arm="$(shasum -a 256 "$tmp/lidelle-$version-arm64.dmg")"
intel="$(shasum -a 256 "$tmp/lidelle-$version-amd64.dmg")"

# For the first release use the template. Later updates preserve edits to
# the published cask.
cask="$root/Casks/lidelle.rb"
source="$cask"
if [ ! -f "$source" ]; then
  source="$cask.in"
fi
awk -v version="$version" -v arm="${arm%% *}" -v intel="${intel%% *}" -v repo="$repo" '
  /^  version "[^"]*"$/ { $0 = "  version \"" version "\""; versions++ }
  /^  sha256 arm:   "[^"]*",$/ { $0 = "  sha256 arm:   \"" arm "\","; arms++ }
  /^         intel: "[^"]*"$/ { $0 = "         intel: \"" intel "\""; intels++ }
  /^  github = "https:\/\/github\.com\/[^"]*"$/ { $0 = "  github = \"https://github.com/" repo "\""; repos++ }
  { print }
  END {
    if (versions != 1 || arms != 1 || intels != 1 || repos != 1) {
      print "unexpected cask layout; not updating Casks/lidelle.rb" > "/dev/stderr"
      exit 1
    }
  }
' "$source" > "$tmp/lidelle.rb"
mv "$tmp/lidelle.rb" "$cask"
