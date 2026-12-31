#!/bin/sh
# One-command quality gate. Every stage must pass; any failure stops with a non-zero exit.
# Usage: scripts/verify.sh            (Python + Swift tests, build, app bundle, checks)
set -eu
cd "$(dirname "$0")/.."
step() { printf '\n== %s\n' "$1"; }

# Never rebuild underneath an app that is running from this folder (it could crash it mid-use).
if pgrep -f "$(pwd)/build/img_to_ig.app/Contents/MacOS" >/dev/null 2>&1; then
  echo "STOP: img_to_ig is running from build/. Quit it (or run it from /Applications) before rebuilding." >&2
  exit 1
fi
step "1/7 Python tests (the command line tool shares the published-post record)"
PY=""
for p in python3 python3.14 python3.13 python3.12 python3.11; do
  if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; sys.exit(sys.version_info < (3, 11))'; then PY="$p"; break; fi
done
[ -n "$PY" ] || { echo "FAIL: Python 3.11 or later is needed for the tests"; exit 1; }
(cd .. && "$PY" -B -m unittest discover -b -s tests -t .) || { echo "FAIL: Python tests"; exit 1; }

step "2/7 build (debug, warnings shown)"
swift build 2>&1 | tee .build/verify-build.log | grep -E "warning:|error:" || true
grep -q "error:" .build/verify-build.log && { echo "FAIL: build errors"; exit 1; }

step "3/7 unit tests (fake network only)"
TESTS=0; swift test > .build/verify-test.log 2>&1 || TESTS=$?   # its own exit code: every suite prints a "0 failures" line
grep -E "Executed .* tests|error|failed" .build/verify-test.log | tail -5
[ "$TESTS" -eq 0 ] || { echo "FAIL: tests"; exit 1; }

step "4/7 secret scan (source must not contain credentials)"
if grep -rInE "(EAA[A-Za-z0-9]{20,}|IGQV[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY)" Sources scripts Package.swift; then
  echo "FAIL: possible credential in source"; exit 1
fi
echo "ok"

step "5/7 personal data scan (local list, never committed)"
# One term per line in .git/info/personal-terms (accounts, ids, bucket names... of whoever develops here).
# The list stays on this Mac; without it the scan is skipped, so a fresh clone still passes.
TERMS="$(cd "$(git rev-parse --git-common-dir)" && pwd)/info/personal-terms"
if [ -s "$TERMS" ]; then
  # Whole repo: tracked plus untracked-but-not-ignored files (what could be committed next).
  HITS="$(cd "$(git rev-parse --show-toplevel)" && { git grep --untracked -n -I -i -F -f "$TERMS" -- . || true; } | cut -d: -f1,2)"
  # File names too (contents are covered above), and author/committer as well as the message of unpushed commits.
  NAMES="$(cd "$(git rev-parse --show-toplevel)" && git ls-files --cached --others --exclude-standard | grep -c -i -F -f "$TERMS" || true)"
  MSGS="$(git log --format='%an%n%ae%n%cn%n%ce%n%B' '@{upstream}..HEAD' 2>/dev/null | grep -c -i -F -f "$TERMS" || true)"
  if [ -n "$HITS" ] || [ "${NAMES:-0}" -gt 0 ] || [ "${MSGS:-0}" -gt 0 ]; then
    echo "FAIL: personal data found (file:line shown, the matched text is not printed):"
    [ -n "$HITS" ] && echo "$HITS"
    [ "${NAMES:-0}" -gt 0 ] && echo "file names: $NAMES"
    [ "${MSGS:-0}" -gt 0 ] && echo "unpushed commit messages: $MSGS line(s)"
    exit 1
  fi
  echo "ok ($(grep -c . "$TERMS") terms)"
else
  echo "skipped (no .git/info/personal-terms on this Mac)"
fi

step "6/7 app bundle + signature"
./scripts/build_app.sh >/dev/null
codesign --verify --strict build/img_to_ig.app
codesign -dv build/img_to_ig.app 2>&1 | grep -q "flags=.*runtime" || { echo "FAIL: hardened runtime missing"; exit 1; }
echo "ok: build/img_to_ig.app signed (ad-hoc, hardened runtime)"

step "7/7 launch smoke test"
# Run a throw-away COPY and stop only that process (by PID). Never `open` or quit by name: that would close an
# instance somebody is using (e.g. in the middle of publishing). IMG_TO_IG_SMOKE_TEST keeps it off the Keychain and network,
# and the temporary home keeps it off the published-post record of whoever runs this.
SMOKE="$(mktemp -d)"
mkdir "$SMOKE/home"
cp -R build/img_to_ig.app "$SMOKE/img_to_ig.app"
CFFIXED_USER_HOME="$SMOKE/home" IMG_TO_IG_SMOKE_TEST=1 "$SMOKE/img_to_ig.app/Contents/MacOS/img_to_ig" >/dev/null 2>&1 &
PID=$!
sleep 4
if kill -0 "$PID" 2>/dev/null; then echo "ok: app stayed up for 4 seconds"; kill "$PID" 2>/dev/null || true; else echo "FAIL: app did not stay up"; rm -rf "$SMOKE"; exit 1; fi
sleep 1; rm -rf "$SMOKE"

printf '\nALL CHECKS PASSED\n'
echo "Not covered automatically: real Instagram/R2 calls, visual review, first real publish (needs a human)."
