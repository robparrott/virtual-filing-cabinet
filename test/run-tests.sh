#!/usr/bin/env bash
# Test harness for a deployed Virtual Filing Cabinet instance, using the
# synthetic fixtures in test/data/. This runs for real against Drive —
# uploads, waits, downloads, and trashes real files under the named
# instance. Point it at a disposable/test instance (e.g. one made with
# `bin/deploy.sh "Test Filing Cabinet"`), not a real family one.
#
# gws's --upload/--output flags only accept paths within the current
# directory (a gws safety restriction) — this script always runs from the
# repo root and uses test/data/ and test/.tmp/ (gitignored) accordingly.
#
# Output convention: all progress/diagnostic logging goes to stderr; the
# final result (PASS or FAIL) is the ONLY thing written to stdout, so it can
# be captured cleanly, e.g. `result=$(test/run-tests.sh "<name>")` — see
# bin/ci-test.sh.
#
# Usage: test/run-tests.sh <filing-cabinet-name> [scenario]
#   scenario: inbox-to-outbox (default; the only one implemented so far)
#
# Env vars:
#   TEST_TIMEOUT_SECONDS  how long to wait for monitorInbox's trigger to fire
#                         (default 180 = 3 min, matching the 1-min trigger
#                         interval with margin). Set shorter for fast-fail
#                         checks once you know the instance isn't ready.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="test/data"
TMP_DIR="test/.tmp"
TIMEOUT_SECONDS="${TEST_TIMEOUT_SECONDS:-180}"
# shellcheck source=bin/lib.sh
source "${REPO_ROOT}/bin/lib.sh"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") <filing-cabinet-name> [scenario]

Runs test scenarios against a deployed instance using the fixtures in
test/data/ (see test/generate-test-data.py). Real Drive calls: uploads a
fixture into INBOX, waits for the deterministic pipeline to process it, then
downloads and cleans up what it created — never touches anything else in the
instance.

Before running any scenario, validates the instance is actually ready (see
"Readiness check" below) and fails fast with a clear message if not, rather
than waiting the full timeout for something that structurally can't happen.

Scenarios:
  inbox-to-outbox   (default) a fixture dropped in INBOX arrives in OUTBOX
                    unmolested (byte-identical) and is gone from INBOX —
                    exercises MonitorInbox.gs's monitorInbox().

Example:
  $(basename "$0") "Test Filing Cabinet"
EOF
}

if [ "$#" -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  usage
  exit 1
fi

ROOT_NAME="$1"
SCENARIO="${2:-inbox-to-outbox}"

require_cmd gws "install: npm install -g @googleworkspace/cli (or brew install googleworkspace-cli)"
require_cmd gcloud "install: https://cloud.google.com/sdk/docs/install"
require_cmd jq "install via your package manager, e.g. brew install jq"
require_cmd shasum "should ship with macOS/most Linux distros"

setup_gws_auth
cd "${REPO_ROOT}"
mkdir -p "${TMP_DIR}"

# ---------------------------------------------------------------------------
# Readiness check — confirms the instance's Drive folder tree and Apps
# Script project both exist before attempting any scenario. This is a
# STRUCTURAL check only: it cannot verify that Script Properties are set or
# that installTrigger() was run (those aren't visible via the Drive API) —
# see docs/testing-plan.md. If those manual steps weren't done, the actual
# scenario below will still fail (monitorInbox will error or never run), but
# at least this check rules out the more basic "instance doesn't exist /
# isn't fully deployed" case immediately instead of after a long wait.
# ---------------------------------------------------------------------------
echo "Checking that '${ROOT_NAME}' is ready..." >&2

ROOT_ID=$(lookup_folder "${ROOT_NAME}")
if [ -z "$ROOT_ID" ]; then
  echo "NOT READY: no Drive folder named '${ROOT_NAME}'. Deploy it first:" >&2
  echo "  bin/deploy.sh \"${ROOT_NAME}\"" >&2
  echo "FAIL"
  exit 1
fi

PROCESSING_ID=$(lookup_folder "PROCESSING" "${ROOT_ID}")
INBOX_ID=$(lookup_folder "INBOX" "${ROOT_ID}")
OUTBOX_ID=$(lookup_folder "OUTBOX" "${PROCESSING_ID}")
ARCHIVE_ID=$(lookup_folder "ARCHIVE" "${ROOT_ID}")
CABINET_ID=$(lookup_folder "CABINET" "${ROOT_ID}")
SCRIPT_ID=$(gws drive files list \
  --params "$(jq -n --arg q "mimeType='application/vnd.google-apps.script' and '${ROOT_ID}' in parents and trashed=false" '{q: $q, fields: "files(id)"}')" \
  | jq -r '.files[0].id // empty')

READY=true
check_ready() {
  if [ -n "$2" ]; then
    echo "  OK: $1 present" >&2
  else
    echo "  MISSING: $1" >&2
    READY=false
  fi
}
check_ready "PROCESSING/"        "$PROCESSING_ID"
check_ready "INBOX/"             "$INBOX_ID"
check_ready "PROCESSING/OUTBOX/" "$OUTBOX_ID"
check_ready "ARCHIVE/"           "$ARCHIVE_ID"
check_ready "CABINET/"           "$CABINET_ID"
check_ready "Apps Script project" "$SCRIPT_ID"

if [ "$READY" != true ]; then
  echo "NOT READY: '${ROOT_NAME}' is missing structure above. Re-run:" >&2
  echo "  bin/deploy.sh \"${ROOT_NAME}\"" >&2
  echo "FAIL"
  exit 1
fi
echo "  '${ROOT_NAME}' structure looks ready. (Note: this can't verify Script" >&2
echo "  Properties or installTrigger() were completed — see docs/setup-checklist.md" >&2
echo "  if the scenario below times out waiting for monitorInbox.)" >&2

PASS_COUNT=0
FAIL_COUNT=0

pass() { echo "  PASS: $1" >&2; PASS_COUNT=$((PASS_COUNT + 1)); }
fail() { echo "  FAIL: $1" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# find_by_name_in NAME PARENT_ID — prints file id, or nothing
find_by_name_in() {
  local name="$1" parent="$2"
  gws drive files list \
    --params "$(jq -n --arg q "name='${name}' and '${parent}' in parents and trashed=false" '{q: $q, fields: "files(id)"}')" \
    | jq -r '.files[0].id // empty'
}

test_inbox_to_outbox() {
  echo "=== inbox-to-outbox: a file dropped in INBOX arrives in OUTBOX unmolested ===" >&2

  local fixture="${DATA_DIR}/receipt-textual.pdf"
  local test_name
  test_name="harness-receipt-textual-$(date +%s).pdf"
  local original_hash
  original_hash=$(shasum -a 256 "${fixture}" | awk '{print $1}')

  echo "Uploading ${fixture} as '${test_name}' into INBOX..." >&2
  local file_id
  file_id=$(gws drive files create \
    --json "$(jq -n --arg name "$test_name" --argjson parents "$(jq -n --arg p "$INBOX_ID" '[$p]')" \
      '{name: $name, parents: $parents}')" \
    --upload "${fixture}" \
    | jq -r '.id')

  if [ -z "$file_id" ] || [ "$file_id" = "null" ]; then
    fail "upload to INBOX failed, aborting this scenario"
    return
  fi
  echo "  uploaded (file id: ${file_id})" >&2

  echo "Waiting for monitorInbox (up to ${TIMEOUT_SECONDS}s — its time trigger runs" >&2
  echo "  every 1 min; run monitorInbox() manually from the Apps Script editor to" >&2
  echo "  speed this up, or set TEST_TIMEOUT_SECONDS to fail faster)..." >&2
  local waited=0 interval=5 found_id=""
  while [ "$waited" -lt "$TIMEOUT_SECONDS" ]; do
    found_id=$(find_by_name_in "$test_name" "$OUTBOX_ID")
    [ -n "$found_id" ] && break
    sleep "$interval"
    waited=$((waited + interval))
  done

  if [ -z "$found_id" ]; then
    fail "'${test_name}' never appeared in OUTBOX within ${TIMEOUT_SECONDS}s"
    echo "  (leaving it in INBOX for inspection — file id: ${file_id})" >&2
    return
  fi
  pass "'${test_name}' appeared in OUTBOX after ${waited}s"

  local still_in_inbox
  still_in_inbox=$(find_by_name_in "$test_name" "$INBOX_ID")
  if [ -n "$still_in_inbox" ]; then
    fail "'${test_name}' is in BOTH INBOX and OUTBOX (should be a move, not a copy)"
  else
    pass "'${test_name}' is gone from INBOX (moved, not copied)"
  fi

  local downloaded="${TMP_DIR}/${test_name}"
  gws drive files get \
    --params "$(jq -n --arg id "$found_id" '{fileId: $id, alt: "media"}')" \
    --output "${downloaded}" \
    >/dev/null

  if [ -f "${downloaded}" ]; then
    local downloaded_hash
    downloaded_hash=$(shasum -a 256 "${downloaded}" | awk '{print $1}')
    if [ "$original_hash" = "$downloaded_hash" ]; then
      pass "OUTBOX content is byte-identical to the original (unmolested)"
    else
      fail "OUTBOX content hash differs from the original (${original_hash} vs ${downloaded_hash})"
    fi
  else
    fail "could not download the OUTBOX file to verify its content"
  fi

  echo "Cleaning up (trashing the test file from OUTBOX)..." >&2
  gws drive files update \
    --params "$(jq -n --arg id "$found_id" '{fileId: $id}')" \
    --json '{"trashed": true}' \
    >/dev/null
  rm -f "${downloaded}"
}

case "$SCENARIO" in
  inbox-to-outbox) test_inbox_to_outbox ;;
  *)
    echo "Unknown scenario: ${SCENARIO}" >&2
    usage
    echo "FAIL"
    exit 1
    ;;
esac

rmdir "${TMP_DIR}" 2>/dev/null || true

echo "" >&2
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed" >&2
if [ "$FAIL_COUNT" -eq 0 ]; then
  echo "PASS"
  exit 0
else
  echo "FAIL"
  exit 1
fi
