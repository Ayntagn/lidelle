#!/bin/bash
set -euo pipefail

# Run in a logged-in macOS session with accessibility access for System Events.
# Close any existing LiteEdit windows before starting the isolated fixture.
bundle="${1:-LiteEdit.app}"
bundle="$(cd "$(dirname "$bundle")" && pwd -P)/$(basename "$bundle")"
helper="$bundle/Contents/Helpers/lite"
[[ -x "$helper" ]] || { echo "Build LiteEdit.app first." >&2; exit 1; }
if pgrep -x LiteEdit >/dev/null; then
  echo "Close LiteEdit before running the cold-launch fixture." >&2
  exit 1
fi

scratch="$(mktemp -d /tmp/lite-git-editor.XXXXXX)"
git_pid=
cleanup() {
  if [[ -n "$git_pid" ]]; then kill "$git_pid" 2>/dev/null || true; fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
mkdir -p "$scratch/bin" "$scratch/repo"
ln -s "$helper" "$scratch/bin/lite"
export PATH="$scratch/bin:$PATH"
export GIT_EDITOR='lite --wait'
git -C "$scratch/repo" init --quiet
(
  cd "$scratch/repo"
  lite .
)

git -C "$scratch/repo" -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
  commit --allow-empty --edit --message "LiteEdit wait fixture" >"$scratch/git.log" 2>&1 &
git_pid=$!

if ! /usr/bin/osascript <<'APPLESCRIPT'
tell application "System Events"
    repeat 100 times
        set matches to application processes whose bundle identifier is "com.liteedit.app"
        if (count of matches) is 1 then
            set liteProcess to first item of matches
            tell liteProcess
                if (count of windows whose name ends with "COMMIT_EDITMSG") is 1 then
                    return
                end if
            end tell
        end if
        delay 0.1
    end repeat
    error "LiteEdit did not open Git's commit message."
end tell
APPLESCRIPT
then
  cat "$scratch/git.log" >&2
  exit 1
fi

kill -0 "$git_pid"
if git -C "$scratch/repo" rev-parse --verify HEAD >/dev/null 2>&1; then
  echo "Git committed before its editor tab closed." >&2
  exit 1
fi

/usr/bin/osascript <<'APPLESCRIPT'
tell application "System Events"
    set liteProcess to first application process whose bundle identifier is "com.liteedit.app"
    tell liteProcess
        if (count of windows whose name ends with "COMMIT_EDITMSG") is not 1 then
            error "Git's editor tab is no longer active."
        end if
        set frontmost to true
    end tell
    keystroke "w" using command down
end tell
APPLESCRIPT

for ((attempt=0; attempt<100; attempt++)); do
  if ! kill -0 "$git_pid" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$git_pid" 2>/dev/null; then
  echo "Git is still waiting after the editor tab closed." >&2
  cat "$scratch/git.log" >&2
  exit 1
fi
wait "$git_pid"
git_pid=
[[ "$(git -C "$scratch/repo" log -1 --format=%s)" == "LiteEdit wait fixture" ]]
echo "Git waited for the LiteEdit tab to close and committed successfully."
