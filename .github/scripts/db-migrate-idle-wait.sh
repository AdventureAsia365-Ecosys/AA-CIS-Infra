#!/usr/bin/env bash
# AA-1425 (lesson S307, run 47717620552): the DB Isolation Probe waits while a DB Migrate run is active.
#
# A DB Migrate run-script logs in as the RDS master for a few seconds; the probe's cell
# sessions.master_break_glass_only fails on any master session but its own, so a probe that meets a run-script reports
# a false red. The probe keeps its own concurrency group on purpose (a pending run in a shared group cancels the older
# pending one, so a nightly probe would cancel a queued migration, AA-993 M3); this script waits instead.
#
#   db-migrate-idle-wait.sh     exit 0 = no DB Migrate run queued or in progress (the probe may run),
#                               1 = still active after the bound, or the run list failed MAX_LIST_ERRORS times in a
#                                   row (nothing probed; rerun the probe after the run)
#
# Needs GH_TOKEN (actions: read) and GITHUB_REPOSITORY. WAIT_SECONDS (default 60) and MAX_TRIES (default 15: one
# running plus one pending DB Migrate run; the job has 30 min) bound the wait; tests set them and put a fake `gh` first on PATH.
set -euo pipefail

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
WAIT_SECONDS="${WAIT_SECONDS:-60}"
MAX_TRIES="${MAX_TRIES:-15}"
MAX_LIST_ERRORS=3  # one failed API call is not a red probe after a good apply
LIST_ERRORS=0
# "waiting" (held for an environment approval) is left out: no session is open, and it can sit there for days.
ACTIVE_JQ='[.[] | select(.status == "in_progress" or .status == "queued" or .status == "pending")] | length'

for i in $(seq 1 "$MAX_TRIES"); do
  if ! ACTIVE=$(gh run list -R "$GITHUB_REPOSITORY" --workflow db-migrate.yml --limit 20 --json status --jq "$ACTIVE_JQ"); then
    LIST_ERRORS=$((LIST_ERRORS + 1))
    if [ "$LIST_ERRORS" -ge "$MAX_LIST_ERRORS" ]; then
      echo "::error::cannot list DB Migrate runs (actions: read missing?): refusing to probe blind"
      exit 1
    fi
    echo "listing DB Migrate runs failed ($LIST_ERRORS/$MAX_LIST_ERRORS): trying again in ${WAIT_SECONDS}s"
    sleep "$WAIT_SECONDS"
    continue
  fi
  LIST_ERRORS=0
  if [ "${ACTIVE:-0}" = "0" ]; then
    echo "no DB Migrate run queued or in progress: probing"
    exit 0
  fi
  echo "DB Migrate runs active: $ACTIVE (a run-script logs in as master); waiting ${WAIT_SECONDS}s ($i/$MAX_TRIES)"
  [ "$i" -lt "$MAX_TRIES" ] && sleep "$WAIT_SECONDS"
done
echo "::error::a DB Migrate run is still active: not probed (sessions.master_break_glass_only would be a false red); dispatch the probe again after the run"
exit 1
