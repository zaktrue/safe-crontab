#!/bin/bash
# =============================================================================
# smoke_test.sh: self-contained smoke test for safe-crontab
# =============================================================================
# Does NOT touch the real crontab. A fake `crontab` command is written to a
# temporary directory and prepended to PATH; it reads/writes a plain state
# file instead of talking to cron. SAFE_CRONTAB_DIR is pointed at a temp
# directory too, so nothing outside the temp workdir is touched.
#
# Run directly: bash tests/smoke_test.sh
# =============================================================================

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$HERE/.." && pwd)"
SCRIPT="$PROJECT_ROOT/safe-crontab"

WORKDIR="$(mktemp -d)"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

FAKE_BIN="$WORKDIR/fakebin"
mkdir -p "$FAKE_BIN"
STATE="$WORKDIR/fake_crontab_state"
export FAKE_CRONTAB_STATE="$STATE"

# --- Fake crontab: supports -l, -n (no-op), and install-from-file ----------
# FAKE_CRONTAB_L_FAIL_MODE lets individual tests force `crontab -l` to fail
# in a specific way, to exercise safe-crontab's fail-closed handling of
# `crontab -l` errors that are NOT the normal "no crontab yet" case:
#   unset / "ok"    normal behaviour (read $STATE, or "no crontab" if absent)
#   "other"         fails with an unrelated error, e.g. a broken cron daemon
cat > "$FAKE_BIN/crontab" <<'FAKE_EOF'
#!/bin/bash
# Fake crontab for smoke testing only. State lives in $FAKE_CRONTAB_STATE.
STATE="${FAKE_CRONTAB_STATE:?FAKE_CRONTAB_STATE not set}"

if [ "$1" = "-l" ]; then
    if [ "${FAKE_CRONTAB_L_FAIL_MODE:-}" = "other" ]; then
        echo "crontab: temporary failure reading crontab database" >&2
        exit 1
    fi
    if [ -f "$STATE" ]; then
        cat "$STATE"
        exit 0
    else
        echo "crontab: no crontab for tester" >&2
        exit 1
    fi
elif [ "$1" = "-n" ]; then
    # Dry-run syntax check stub: no-op, just confirm the file is readable.
    if [ -r "$2" ]; then
        exit 0
    else
        echo "crontab: error reading $2" >&2
        exit 1
    fi
else
    FILE="$1"
    if [ ! -r "$FILE" ]; then
        echo "crontab: error opening $FILE" >&2
        exit 1
    fi
    cp "$FILE" "$STATE"
    exit 0
fi
FAKE_EOF
chmod +x "$FAKE_BIN/crontab"

export PATH="$FAKE_BIN:$PATH"
export SAFE_CRONTAB_DIR="$WORKDIR/safe-crontab-dir"
export SAFE_CRONTAB_LOCK="$WORKDIR/test.lock"

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

backup_count() {
    # "|| true" avoids the same pipefail trap safe-crontab itself guards
    # against: an empty backups dir makes the ls glob match nothing, which
    # would otherwise abort this whole test script under set -e.
    ls -1 "$SAFE_CRONTAB_DIR/backups"/crontab_*.bak 2>/dev/null | wc -l | tr -d ' ' || true
}

# =============================================================================
# Test 1: first-ever install succeeds (no existing crontab, no backups yet)
# =============================================================================
rm -f "$STATE"
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n' > "$WORKDIR/first.txt"

set +e
"$SCRIPT" "$WORKDIR/first.txt" > "$WORKDIR/out1.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "first-ever install succeeds (exit 0)"; else
    fail "first-ever install succeeds (exit 0, got $RC)"; cat "$WORKDIR/out1.log"
fi

if [ -f "$STATE" ] && diff -q "$WORKDIR/first.txt" "$STATE" > /dev/null 2>&1; then
    pass "first-ever install content matches source file"
else
    fail "first-ever install content matches source file"
fi

# No backup exists on a first install, so the completion message must say
# so rather than pointing at a backup file that was never written.
if grep -q "No backup was taken" "$WORKDIR/out1.log" && ! grep -q "install complete. Backup:" "$WORKDIR/out1.log"; then
    pass "first-ever install completion message does not claim a backup"
else
    fail "first-ever install completion message does not claim a backup"
fi

# =============================================================================
# Test 2: normal replace succeeds and creates a backup
# =============================================================================
sleep 1
BEFORE=$(backup_count)
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n2 0 * * * /bin/true\n' > "$WORKDIR/second.txt"

set +e
"$SCRIPT" "$WORKDIR/second.txt" > "$WORKDIR/out2.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "normal replace succeeds (exit 0)"; else
    fail "normal replace succeeds (exit 0, got $RC)"; cat "$WORKDIR/out2.log"
fi

AFTER=$(backup_count)
if [ "$AFTER" -gt "$BEFORE" ]; then
    pass "normal replace created a backup of the prior crontab"
else
    fail "normal replace created a backup of the prior crontab (before=$BEFORE after=$AFTER)"
fi

if diff -q "$WORKDIR/second.txt" "$STATE" > /dev/null 2>&1; then
    pass "normal replace content matches source file"
else
    fail "normal replace content matches source file"
fi

# =============================================================================
# Test 3: big shrink refused without --force-shrink
# =============================================================================
sleep 1
printf '0 0 * * * /bin/true\n' > "$WORKDIR/shrink.txt"

set +e
"$SCRIPT" "$WORKDIR/shrink.txt" > "$WORKDIR/out3.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 1 ]; then pass "big shrink refused without --force-shrink (exit 1)"; else
    fail "big shrink refused without --force-shrink (exit 1, got $RC)"; cat "$WORKDIR/out3.log"
fi

if diff -q "$WORKDIR/second.txt" "$STATE" > /dev/null 2>&1; then
    pass "refused shrink left the live crontab unchanged"
else
    fail "refused shrink left the live crontab unchanged"
fi

# =============================================================================
# Test 4: big shrink accepted with --force-shrink
# =============================================================================
sleep 1
set +e
"$SCRIPT" "$WORKDIR/shrink.txt" --force-shrink > "$WORKDIR/out4.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "shrink accepted with --force-shrink (exit 0)"; else
    fail "shrink accepted with --force-shrink (exit 0, got $RC)"; cat "$WORKDIR/out4.log"
fi

if diff -q "$WORKDIR/shrink.txt" "$STATE" > /dev/null 2>&1; then
    pass "forced shrink content matches source file"
else
    fail "forced shrink content matches source file"
fi

# =============================================================================
# Test 5: verify-after-install ran and found no hash mismatch
# =============================================================================
if grep -q "Crontab installed" "$WORKDIR/out4.log"; then
    pass "verify-after-install step logged a successful install"
else
    fail "verify-after-install step logged a successful install"
fi

if grep -qi "does not byte-match" "$WORKDIR/out4.log"; then
    fail "verify-after-install found no hash mismatch (a mismatch warning was logged)"
else
    pass "verify-after-install found no hash mismatch"
fi

# =============================================================================
# Test 6: crontab -l failing for a reason OTHER than "no crontab" is
# fail-closed: the shrink guard must not be silently skipped, so the whole
# install is refused, nothing is installed, and the live crontab (the
# "second.txt" state left over from Test 4's forced shrink) is untouched.
# =============================================================================
sleep 1
PRE_TEST6_STATE_HASH=$(sha256sum < "$STATE")
BEFORE=$(backup_count)
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n' > "$WORKDIR/test6.txt"

set +e
FAKE_CRONTAB_L_FAIL_MODE=other "$SCRIPT" "$WORKDIR/test6.txt" > "$WORKDIR/out6.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 1 ]; then pass "crontab -l failure (non-'no crontab') aborts with exit 1"; else
    fail "crontab -l failure (non-'no crontab') aborts with exit 1 (got $RC)"; cat "$WORKDIR/out6.log"
fi

POST_TEST6_STATE_HASH=$(sha256sum < "$STATE")
if [ "$PRE_TEST6_STATE_HASH" = "$POST_TEST6_STATE_HASH" ]; then
    pass "fail-closed crontab -l error left the live crontab unchanged"
else
    fail "fail-closed crontab -l error left the live crontab unchanged"
fi

AFTER=$(backup_count)
if [ "$AFTER" -eq "$BEFORE" ]; then
    pass "fail-closed crontab -l error did not create a spurious backup"
else
    fail "fail-closed crontab -l error did not create a spurious backup (before=$BEFORE after=$AFTER)"
fi

if grep -qi "shrink guard cannot run blind" "$WORKDIR/out6.log"; then
    pass "fail-closed crontab -l error printed a clear reason"
else
    fail "fail-closed crontab -l error printed a clear reason"
fi

# =============================================================================
# Test 7: SAFE_CRONTAB_LOG_FILE redirects logging away from the default
# location, and its parent directory is created on demand.
# =============================================================================
sleep 1
CUSTOM_LOG="$WORKDIR/custom-logs/redirected.log"
DEFAULT_LOG="$SAFE_CRONTAB_DIR/safe-crontab.log"
DEFAULT_LOG_SIZE_BEFORE=$(wc -c < "$DEFAULT_LOG" | tr -d ' ')
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n' > "$WORKDIR/test7.txt"

set +e
SAFE_CRONTAB_LOG_FILE="$CUSTOM_LOG" "$SCRIPT" "$WORKDIR/test7.txt" > "$WORKDIR/out7.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "install with SAFE_CRONTAB_LOG_FILE succeeds (exit 0)"; else
    fail "install with SAFE_CRONTAB_LOG_FILE succeeds (exit 0, got $RC)"; cat "$WORKDIR/out7.log"
fi

if [ -f "$CUSTOM_LOG" ] && grep -q "safe-crontab install complete" "$CUSTOM_LOG"; then
    pass "SAFE_CRONTAB_LOG_FILE received the install log (parent dir auto-created)"
else
    fail "SAFE_CRONTAB_LOG_FILE received the install log (parent dir auto-created)"
fi

DEFAULT_LOG_SIZE_AFTER=$(wc -c < "$DEFAULT_LOG" | tr -d ' ')
if [ "$DEFAULT_LOG_SIZE_AFTER" -eq "$DEFAULT_LOG_SIZE_BEFORE" ]; then
    pass "default log untouched when SAFE_CRONTAB_LOG_FILE is set"
else
    fail "default log untouched when SAFE_CRONTAB_LOG_FILE is set (before=$DEFAULT_LOG_SIZE_BEFORE after=$DEFAULT_LOG_SIZE_AFTER)"
fi

# =============================================================================
# Test 8: post-install hook runs via bash -c, so the hook value may carry
# arguments. The fake hook records its $1 to a marker file; the marker must
# show the argument ("protect") actually arrived.
# =============================================================================
sleep 1
HOOK_SCRIPT="$WORKDIR/fake_hook.sh"
HOOK_MARKER="$WORKDIR/hook_marker"
rm -f "$HOOK_MARKER"
cat > "$HOOK_SCRIPT" <<'HOOK_EOF'
#!/bin/bash
# Fake post-install hook for smoke testing: record the first argument.
echo "hook-ran arg1=${1:-<none>}" > "${HOOK_MARKER:?HOOK_MARKER not set}"
HOOK_EOF
chmod +x "$HOOK_SCRIPT"
export HOOK_MARKER
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n2 0 * * * /bin/true\n' > "$WORKDIR/test8.txt"

set +e
SAFE_CRONTAB_POST_INSTALL_HOOK="bash $HOOK_SCRIPT protect" "$SCRIPT" "$WORKDIR/test8.txt" > "$WORKDIR/out8.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "install with an argument-carrying hook succeeds (exit 0)"; else
    fail "install with an argument-carrying hook succeeds (exit 0, got $RC)"; cat "$WORKDIR/out8.log"
fi

if [ -f "$HOOK_MARKER" ] && grep -q "hook-ran arg1=protect" "$HOOK_MARKER"; then
    pass "post-install hook fired and its 'protect' argument arrived as \$1"
else
    fail "post-install hook fired and its 'protect' argument arrived as \$1 (marker: $(cat "$HOOK_MARKER" 2>/dev/null || echo missing))"
fi

if grep -q "Post-install hook completed" "$WORKDIR/out8.log"; then
    pass "post-install hook completion was logged"
else
    fail "post-install hook completion was logged"
fi

# =============================================================================
# Test 9: legacy hook form still works: the hook value is a plain executable
# script path with no arguments and no "bash" prefix, exactly what earlier
# versions required. Under the bash -c contract this must keep working.
# =============================================================================
sleep 1
rm -f "$HOOK_MARKER"
printf '0 0 * * * /bin/true\n1 0 * * * /bin/true\n2 0 * * * /bin/true\n3 0 * * * /bin/true\n' > "$WORKDIR/test9.txt"

set +e
SAFE_CRONTAB_POST_INSTALL_HOOK="$HOOK_SCRIPT" "$SCRIPT" "$WORKDIR/test9.txt" > "$WORKDIR/out9.log" 2>&1
RC=$?
set -e

if [ "$RC" -eq 0 ]; then pass "install with a legacy executable-path hook succeeds (exit 0)"; else
    fail "install with a legacy executable-path hook succeeds (exit 0, got $RC)"; cat "$WORKDIR/out9.log"
fi

if [ -f "$HOOK_MARKER" ] && grep -q "hook-ran arg1=<none>" "$HOOK_MARKER"; then
    pass "legacy executable-path hook fired with no arguments, as before"
else
    fail "legacy executable-path hook fired with no arguments, as before (marker: $(cat "$HOOK_MARKER" 2>/dev/null || echo missing))"
fi

if grep -q "Post-install hook completed" "$WORKDIR/out9.log"; then
    pass "legacy executable-path hook completion was logged"
else
    fail "legacy executable-path hook completion was logged"
fi

echo ""
echo "======================================"
echo "Smoke test results: $PASS passed, $FAIL failed"
echo "======================================"

if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
exit 0
