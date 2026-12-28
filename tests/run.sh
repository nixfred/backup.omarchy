#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
pass=0
ok() { pass=$((pass+1)); printf '  ✓ %s\n' "$1"; }
export PATH="$PWD/tests/bin:/usr/bin:/bin"
# Pin a host-neutral fixture unit so results do not depend on the machine
# running the suite. Production collectors resolve $(hostname)-backup.
export BACKUP_MONITOR_UNIT=fixture-backup
export BACKUP_MONITOR_LOG=/dev/null
chmod +x tests/bin/systemctl tests/bin/journalctl
completed="=== Backup completed: $(date) ==="
snapshot='snapshot 17e1da2d saved'
timeout_log=$(printf '%s\n' "$completed" "$snapshot" '=== Backup started: Fri Aug 28 05:13:41 PM EDT 2026 ===' \
  'fixture-backup.service: start operation timed out. Terminating.' \
  'fixture-backup.service: Main process exited, code=exited, status=130/n/a' \
  "fixture-backup.service: Failed with result 'timeout'.")
export JOURNAL_CAT="$timeout_log" JOURNAL_ISO="$timeout_log"
out=$(./status)
jq -e '.state=="failed" and .result=="timeout (status 130)" and .failures7d==1' <<<"$out" >/dev/null \
  && ok 'latest timeout/status 130 overrides misleading systemctl Result=success' \
  || { printf '  ✗ timeout fixture: %s\n' "$out"; exit 1; }

retry_log=$(printf '%s\n' "$timeout_log" "=== Backup started: $(date --date='2 minutes ago') ===" \
  'snapshot 077410ae saved' "=== Backup completed: $(date) ===")
export JOURNAL_CAT="$retry_log" JOURNAL_ISO="$retry_log"
out=$(./status)
jq -e '.state=="healthy" and .result=="success" and .snapshot=="077410ae" and .failures7d==1' <<<"$out" >/dev/null \
  && ok 'successful retry clears current failure but retains historical failure count' \
  || { printf '  ✗ retry fixture: %s\n' "$out"; exit 1; }

# The journal lost recent runs; the backup script's log still has them.
log=$(mktemp); trap 'rm -f "$log"' EXIT
export BACKUP_MONITOR_LOG="$log"
stale_log=$(printf '%s\n' 'snapshot 1111aaaa saved' "=== Backup completed: $(date --date='4 days ago') ===")
export JOURNAL_CAT="$stale_log" JOURNAL_ISO="$stale_log"
printf '%s\n' 'snapshot 2222bbbb saved' "=== Backup completed: $(date) ===" > "$log"
out=$(./status)
jq -e '.state=="healthy" and .snapshot=="2222bbbb"' <<<"$out" >/dev/null \
  && ok 'log file completion wins over a stale journal' \
  || { printf '  ✗ stale journal fixture: %s\n' "$out"; exit 1; }

printf '%s\n' 'snapshot 2222bbbb saved' "=== Backup completed: $(date --date='4 days ago') ===" > "$log"
out=$(./status)
jq -e '.state=="failed"' <<<"$out" >/dev/null \
  && ok 'stale completion in both sources still reads as failed' \
  || { printf '  ✗ stale log fixture: %s\n' "$out"; exit 1; }

printf '%s\n' 'snapshot 2222bbbb saved' "=== Backup completed: $(date --date='1 hour ago') ===" > "$log"
export JOURNAL_CAT="$timeout_log" JOURNAL_ISO="$timeout_log"
out=$(./status)
jq -e '.state=="failed" and .result=="timeout (status 130)"' <<<"$out" >/dev/null \
  && ok 'failure after the last logged completion still reads as failed' \
  || { printf '  ✗ new failure fixture: %s\n' "$out"; exit 1; }

unix_failure() { printf "%s.123456 host systemd[1]: fixture-backup.service: Failed with result 'timeout'." "$(date --date="$1" +%s)"; }
out=$(JOURNAL_UNIX=$(unix_failure '2 hours ago') ./status)
jq -e '.state=="healthy" and .result=="success"' <<<"$out" >/dev/null \
  && ok 'failure older than the last logged completion is cleared' \
  || { printf '  ✗ old failure fixture: %s\n' "$out"; exit 1; }
out=$(JOURNAL_UNIX=$(unix_failure '10 minutes ago') ./status)
jq -e '.state=="failed"' <<<"$out" >/dev/null \
  && ok 'failure newer than the last logged completion is kept' \
  || { printf '  ✗ newer failure fixture: %s\n' "$out"; exit 1; }

# Targeted edge cases for log fallback and failure timestamps.
fresh_journal=$(printf '%s\n' 'snapshot 3333cccc saved' "=== Backup completed: $(date) ===")
export JOURNAL_CAT="$fresh_journal" JOURNAL_ISO="$fresh_journal"
out=$(BACKUP_MONITOR_LOG=/nonexistent/restic-backup.log ./status)
jq -e '.state=="healthy" and .snapshot=="3333cccc"' <<<"$out" >/dev/null \
  && ok 'missing backup log falls back cleanly to journal' \
  || { printf '  ✗ missing log fixture: %s\n' "$out"; exit 1; }

printf '%s\n' 'snapshot 2222bbbb saved' "=== Backup completed: $(date --date='4 days ago') ===" > "$log"
out=$(./status)
jq -e '.state=="healthy" and .snapshot=="3333cccc"' <<<"$out" >/dev/null \
  && ok 'newer journal completion wins over a stale backup log' \
  || { printf '  ✗ stale log with fresh journal fixture: %s\n' "$out"; exit 1; }

export JOURNAL_CAT="$stale_log" JOURNAL_ISO="$stale_log"
printf '%s\n' 'snapshot 2222bbbb saved' '=== Backup completed:    ===' > "$log"
out=$(./status)
jq -e '.state=="failed" and .snapshot=="1111aaaa"' <<<"$out" >/dev/null \
  && ok 'whitespace-only log completion does not resolve to midnight today' \
  || { printf '  ✗ blank timestamp fixture: %s\n' "$out"; exit 1; }

same_ts=$(date)
same_journal=$(printf '%s\n' 'snapshot 4444dddd saved' "=== Backup completed: $same_ts ===")
export JOURNAL_CAT="$same_journal" JOURNAL_ISO="$same_journal"
printf '%s\n' "=== Backup completed: $same_ts ===" > "$log"
out=$(./status)
jq -e '.state=="healthy" and .snapshot=="4444dddd"' <<<"$out" >/dev/null \
  && ok 'equal-epoch log without a snapshot preserves the journal snapshot' \
  || { printf '  ✗ equal-epoch snapshot fixture: %s\n' "$out"; exit 1; }

gate_journal=$(printf '%s\n' "$timeout_log" 'gate: SKIP - last backup 2h ago (< 6h)')
export JOURNAL_CAT="$gate_journal" JOURNAL_ISO="$gate_journal"
printf '%s\n' 'snapshot 5555eeee saved' "=== Backup completed: $(date --date='1 hour ago') ===" > "$log"
out=$(SYSTEMCTL_RESULT=exec-condition JOURNAL_UNIX=$(unix_failure '2 hours ago') ./status)
jq -e '.state=="healthy" and .result=="success" and .skipped=="yes" and .skipReason=="last backup 2h ago (< 6h)"' <<<"$out" >/dev/null \
  && ok 'exec-condition skip stays healthy when an older journal failure is superseded by the log' \
  || { printf '  ✗ exec-condition superseded failure fixture: %s\n' "$out"; exit 1; }

no_exit_fail=$(printf '%s\n' "$completed" "$snapshot" "fixture-backup.service: Failed with result 'resources'.")
export JOURNAL_CAT="$no_exit_fail" JOURNAL_ISO="$no_exit_fail"
out=$(BACKUP_MONITOR_LOG=/dev/null ./status)
jq -e '.state=="failed" and .result=="resources"' <<<"$out" >/dev/null \
  && ok 'failure without an exit status line still reports failed cleanly' \
  || { printf '  ✗ no-exit-status failure fixture: %s\n' "$out"; exit 1; }
printf '%s\n' "$pass passed"
