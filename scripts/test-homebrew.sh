#!/bin/sh
# Exercise release updates without downloading or installing the app.
# Expected wrapper lines contain literal shell variables.
# shellcheck disable=SC2016
set -eu

root="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir -p "$tmp/scripts" "$tmp/Casks" "$tmp/bin"
cp "$root/scripts/update-homebrew.sh" "$tmp/scripts/"
cp "$root/Casks/lidelle.rb.in" "$tmp/Casks/"
cp "$root/Casks/lidelle.rb.in" "$tmp/original.rb"
cat > "$tmp/bin/gh" <<'SH'
#!/bin/sh
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) shift; test "$1" = example/lidelle ;;
    --dir) shift; dir="$1" ;;
    --pattern) shift; printf '%s\n' "$1" > "$dir/$1" ;;
  esac
  shift
done
SH
chmod +x "$tmp/bin/gh"
PATH="$tmp/bin:$PATH"
export PATH

# The first release generates a cask using the release repository and
# disk image checksums. Later updates keep unrelated edits.
sh "$tmp/scripts/update-homebrew.sh" 0.12.8 example/lidelle
grep -Fxq '  version "0.12.8"' "$tmp/Casks/lidelle.rb"
grep -Fxq '  github = "https://github.com/example/lidelle"' "$tmp/Casks/lidelle.rb"
sed 's/Small, fast code editor/Edited description/; /  app "Lidelle.app"/a\
  zap trash: "~/Library/Lidelle"\
' "$tmp/Casks/lidelle.rb" > "$tmp/edited.rb"
mv "$tmp/edited.rb" "$tmp/Casks/lidelle.rb"
sh "$tmp/scripts/update-homebrew.sh" 0.12.9 example/lidelle
grep -Fxq '  version "0.12.9"' "$tmp/Casks/lidelle.rb"
for arch in arm64 amd64; do
  sum="$(printf 'lidelle-0.12.9-%s.dmg\n' "$arch" | shasum -a 256 | cut -d ' ' -f 1)"
  grep -Fq "\"$sum\"" "$tmp/Casks/lidelle.rb"
done
grep -Fq '  desc "Edited description"' "$tmp/Casks/lidelle.rb"
grep -Fq '  zap trash: "~/Library/Lidelle"' "$tmp/Casks/lidelle.rb"
grep -Fq 'plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null)" != "com.lidelle.go"' "$tmp/Casks/lidelle.rb"
grep -Fxq '    LIDELLE_CLI=1 exec "$exe" "$@"' "$tmp/Casks/lidelle.rb"
cp "$tmp/Casks/lidelle.rb" "$tmp/updated.rb"
sh "$tmp/scripts/update-homebrew.sh" 0.12.9 example/lidelle
cmp "$tmp/updated.rb" "$tmp/Casks/lidelle.rb"

# Missing or duplicate fields must fail before replacing the cask.
for layout in missing duplicate; do
  case "$layout" in
    missing) sed '/^  sha256 /d' "$tmp/original.rb" ;;
    duplicate) cat "$tmp/original.rb"; printf '  version "0.12.2"\n' ;;
  esac > "$tmp/Casks/lidelle.rb"
  cp "$tmp/Casks/lidelle.rb" "$tmp/before.rb"
  if sh "$tmp/scripts/update-homebrew.sh" 0.12.9 example/lidelle > "$tmp/output" 2>&1; then
    echo "accepted the $layout cask layout" >&2
    exit 1
  fi
  grep -Fq 'unexpected cask layout' "$tmp/output"
  cmp "$tmp/before.rb" "$tmp/Casks/lidelle.rb"
done
echo "Homebrew release update tests passed"
