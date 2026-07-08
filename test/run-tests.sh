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
#   scenario: all (default) | inbox-to-outbox | sanitize-fixtures | no-ocr-only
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
  all                 (default) runs every scenario below, in order.
  inbox-to-outbox     a fixture dropped in INBOX arrives in OUTBOX
                      unmolested (byte-identical) and is gone from INBOX —
                      exercises MonitorInbox.gs's monitorInbox().
  sanitize-fixtures   drops each test/data/ fixture type into INBOX and
                      confirms OcrValidation.gs's sanitizeFile_() routes it
                      correctly: already-valid PDFs with no embedded image
                      pass through unchanged; Word/HTML get sanitized into a
                      <name>.pdf in OUTBOX; any PDF/image containing an
                      embedded image (scanned receipts, with or without their
                      own text layer) routes to PROCESSING/REVIEW/no-text-layer/
                      instead of being auto-OCR'd — see OcrValidation.gs's
                      header comment for why; corrupt variants land in
                      PROCESSING/REVIEW/corrupt-file/ (or no-text-layer/ for
                      the junk-bytes HTML case).
  no-ocr-only         isolates just receipt-scanned-no-ocr.pdf for fast
                      iteration, without waiting on the other 8 fixtures
                      sanitize-fixtures also uploads.

Example:
  $(basename "$0") "Test Filing Cabinet"
EOF
}

if [ "$#" -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  usage
  exit 1
fi

ROOT_NAME="$1"
SCENARIO="${2:-all}"

require_cmd gws "install: npm install -g @googleworkspace/cli (or brew install googleworkspace-cli)"
require_cmd gcloud "install: https://cloud.google.com/sdk/docs/install"
require_cmd jq "install via your package manager, e.g. brew install jq"
require_cmd shasum "should ship with macOS/most Linux distros"
require_cmd python3 "install via your package manager, e.g. brew install python3"

MIN_WORD_COUNT=5  # mirrors MIN_WORD_COUNT_ in apps-script/src/OcrValidation.gs —
                  # a raw character count isn't enough: garbled/junk input can
                  # decode into plenty of characters without any real words

# Prefer test/venv's python3 (see test/requirements.txt) if it exists, so
# users don't have to remember to `source test/venv/bin/activate` before
# every run — falls back to the system python3 otherwise.
PYTHON3="python3"
if [ -x "${REPO_ROOT}/test/venv/bin/python3" ]; then
  PYTHON3="${REPO_ROOT}/test/venv/bin/python3"
fi

if ! "$PYTHON3" -c "import pypdf" 2>/dev/null; then
  echo "Missing Python package 'pypdf' (needed to verify a sanitized PDF actually" >&2
  echo "  contains real text, not just that a file with the right name exists)." >&2
  echo "  Install: python3 -m venv test/venv && source test/venv/bin/activate &&" >&2
  echo "           pip install -r test/requirements.txt" >&2
  echo "  (or install pypdf into whichever python3 is on PATH)" >&2
  echo "FAIL"
  exit 1
fi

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
REVIEW_ID=$(lookup_folder "REVIEW" "${PROCESSING_ID}")
NO_TEXT_LAYER_ID=$(lookup_folder "no-text-layer" "${REVIEW_ID}")
CORRUPT_FILE_ID=$(lookup_folder "corrupt-file" "${REVIEW_ID}")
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
check_ready "PROCESSING/"                    "$PROCESSING_ID"
check_ready "INBOX/"                         "$INBOX_ID"
check_ready "PROCESSING/OUTBOX/"             "$OUTBOX_ID"
check_ready "PROCESSING/REVIEW/no-text-layer/" "$NO_TEXT_LAYER_ID"
check_ready "PROCESSING/REVIEW/corrupt-file/"  "$CORRUPT_FILE_ID"
check_ready "ARCHIVE/"                       "$ARCHIVE_ID"
check_ready "CABINET/"                       "$CABINET_ID"
check_ready "Apps Script project"            "$SCRIPT_ID"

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
  test_name="TEST-receipt-textual-$(date +%s).pdf"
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

# wait_for_any_named NAME PARENT_ID TIMEOUT — polls until NAME appears in
# PARENT_ID, printing its file id, or empty if it times out
wait_for_any_named() {
  local name="$1" parent="$2" timeout="$3"
  local waited=0 interval=5 found=""
  while [ "$waited" -lt "$timeout" ]; do
    found=$(find_by_name_in "$name" "$parent")
    [ -n "$found" ] && break
    sleep "$interval"
    waited=$((waited + interval))
  done
  echo "$found"
}

# pdf_word_count PATH — prints the count of real alphabetic word-like tokens
# (4+ letters) across all pages of the PDF at PATH (via pypdf), or 0 if
# extraction fails. This is the whole point of the "sanitized" check below: a
# file merely existing with the right name in OUTBOX proves nothing about
# whether sanitization actually worked, and even a raw extracted-character
# count isn't enough — garbled/junk input can decode into plenty of
# characters (mojibake, replacement chars) without containing any real words.
pdf_word_count() {
  "$PYTHON3" -c "
import re
import sys
try:
    import pypdf
    r = pypdf.PdfReader(sys.argv[1])
    text = ''.join(page.extract_text() or '' for page in r.pages)
    print(len(re.findall(r'[A-Za-z]{4,}', text)))
except Exception:
    print(0)
" "$1"
}

# upload_fixture FIXTURE UPLOAD_NAME — uploads FIXTURE into INBOX under
# UPLOAD_NAME, printing the new file's id (or empty on failure)
upload_fixture() {
  local fixture="${DATA_DIR}/$1" upload_name="$2"
  gws drive files create \
    --json "$(jq -n --arg name "$upload_name" --argjson parents "$(jq -n --arg p "$INBOX_ID" '[$p]')" \
      '{name: $name, parents: $parents}')" \
    --upload "${fixture}" \
    | jq -r '.id'
}

# verify_case UPLOAD_NAME EXPECTATION
#   EXPECTATION: unchanged | sanitized | review-corrupt | review-either | review-no-text
#
# Each test case's upload and verification are otherwise fully independent —
# so all fixtures get uploaded into INBOX up front (see test_sanitize_fixtures
# below) and verified afterward, letting a single monitorInbox trigger cycle
# process the whole batch together instead of each case waiting out its own
# separate poll loop sequentially.
verify_case() {
  local upload_name="$1" expectation="$2"
  echo "--- ${upload_name} (expect: ${expectation}) ---" >&2

  local basename="${upload_name%.*}"
  case "$expectation" in
    unchanged)
      local found
      found=$(wait_for_any_named "$upload_name" "$OUTBOX_ID" "$TIMEOUT_SECONDS")
      if [ -n "$found" ]; then
        pass "${upload_name}: passed through unchanged into OUTBOX"
      else
        fail "${upload_name}: never appeared unchanged in OUTBOX"
      fi
      ;;
    sanitized)
      local sanitized_id
      sanitized_id=$(wait_for_any_named "${basename}.pdf" "$OUTBOX_ID" "$TIMEOUT_SECONDS")
      if [ -z "$sanitized_id" ]; then
        fail "${upload_name}: sanitized PDF never appeared in OUTBOX"
        return
      fi
      pass "${upload_name}: sanitized PDF '${basename}.pdf' appeared in OUTBOX"

      local downloaded="${TMP_DIR}/${basename}.pdf"
      gws drive files get \
        --params "$(jq -n --arg id "$sanitized_id" '{fileId: $id, alt: "media"}')" \
        --output "${downloaded}" \
        >/dev/null

      local word_count
      word_count=$(pdf_word_count "${downloaded}")
      if [ "$word_count" -ge "$MIN_WORD_COUNT" ]; then
        pass "${upload_name}: sanitized PDF has real extractable text (${word_count} word-like tokens)"
      else
        fail "${upload_name}: sanitized PDF has NO real extractable text (${word_count} word-like tokens) — sanitization silently produced a dud"
      fi
      rm -f "${downloaded}"
      ;;
    review-corrupt)
      local found
      found=$(wait_for_any_named "$upload_name" "$CORRUPT_FILE_ID" "$TIMEOUT_SECONDS")
      if [ -n "$found" ]; then
        pass "${upload_name}: routed to PROCESSING/REVIEW/corrupt-file/"
      else
        fail "${upload_name}: never appeared in PROCESSING/REVIEW/corrupt-file/"
      fi
      ;;
    review-either)
      # Some inputs (e.g. junk bytes with an .html extension) may fail Drive's
      # conversion outright (corrupt-file/) or convert but yield no usable
      # text (no-text-layer/), depending on how leniently Drive parses them.
      # Either is a correct "don't silently accept this" outcome.
      local found
      found=$(wait_for_any_named "$upload_name" "$CORRUPT_FILE_ID" "$TIMEOUT_SECONDS")
      if [ -n "$found" ]; then
        pass "${upload_name}: routed to PROCESSING/REVIEW/corrupt-file/"
        return
      fi
      found=$(find_by_name_in "$upload_name" "$NO_TEXT_LAYER_ID")
      if [ -n "$found" ]; then
        pass "${upload_name}: routed to PROCESSING/REVIEW/no-text-layer/"
      else
        fail "${upload_name}: never appeared in either REVIEW/corrupt-file/ or REVIEW/no-text-layer/"
      fi
      ;;
    review-no-text)
      # Any PDF/image with an embedded image is deliberately routed here
      # regardless of whether Drive's conversion finds text — see
      # OcrValidation.gs's header comment on why the OCR-and-re-export
      # auto-fix was rejected (visibly alters the page).
      local found
      found=$(wait_for_any_named "$upload_name" "$NO_TEXT_LAYER_ID" "$TIMEOUT_SECONDS")
      if [ -n "$found" ]; then
        pass "${upload_name}: routed to PROCESSING/REVIEW/no-text-layer/"
      else
        fail "${upload_name}: never appeared in PROCESSING/REVIEW/no-text-layer/"
      fi
      ;;
  esac
}

test_sanitize_fixtures() {
  echo "=== sanitize-fixtures: OcrValidation.gs routes each fixture type correctly ===" >&2
  local ts
  ts="$(date +%s)"

  # Parallel arrays (bash-3.2-safe — no associative arrays, matching the rest
  # of this codebase's conventions) — index i in FIXTURES/UPLOAD_NAMES/
  # EXPECTATIONS all describe the same test case.
  local FIXTURES=(
    "receipt-textual.pdf"
    "receipt-word.docx"
    "receipt-scanned.pdf"
    "receipt-email.html"
    "receipt-scanned-no-ocr.pdf"
    "receipt-textual-corrupt.pdf"
    "receipt-word-corrupt.docx"
    "receipt-scanned-corrupt.pdf"
    "receipt-email-corrupt.html"
  )
  local UPLOAD_NAMES=(
    "TEST-textual-${ts}.pdf"
    "TEST-word-${ts}.docx"
    "TEST-scanned-${ts}.pdf"
    "TEST-email-${ts}.html"
    "TEST-no-ocr-${ts}.pdf"
    "TEST-textual-corrupt-${ts}.pdf"
    "TEST-word-corrupt-${ts}.docx"
    "TEST-scanned-corrupt-${ts}.pdf"
    "TEST-email-corrupt-${ts}.html"
  )
  local EXPECTATIONS=(
    "unchanged"
    "sanitized"
    "review-no-text"
    "sanitized"
    "review-no-text"
    "review-corrupt"
    "review-corrupt"
    "review-corrupt"
    "review-either"
  )

  echo "Uploading all ${#FIXTURES[@]} fixtures into INBOX up front (independent test cases —" >&2
  echo "  batching lets one monitorInbox trigger cycle process them all together)..." >&2
  local i file_id
  for i in "${!FIXTURES[@]}"; do
    file_id=$(upload_fixture "${FIXTURES[$i]}" "${UPLOAD_NAMES[$i]}")
    if [ -z "$file_id" ] || [ "$file_id" = "null" ]; then
      fail "${UPLOAD_NAMES[$i]}: upload to INBOX failed"
      UPLOAD_NAMES[$i]=""  # skip verification below
    else
      echo "  uploaded ${UPLOAD_NAMES[$i]} (id: ${file_id})" >&2
    fi
  done

  echo "Verifying each case's outcome..." >&2
  for i in "${!FIXTURES[@]}"; do
    [ -z "${UPLOAD_NAMES[$i]}" ] && continue
    verify_case "${UPLOAD_NAMES[$i]}" "${EXPECTATIONS[$i]}"
  done

  echo "Note: this scenario doesn't clean up its OUTBOX/REVIEW artifacts — inspect and" >&2
  echo "  remove them manually, or just undeploy this disposable test instance." >&2
}

# Isolates just the no-OCR fixture (receipt-scanned-no-ocr.pdf) — for fast
# iteration without waiting on the other 8 fixtures in the full
# sanitize-fixtures batch. Expected outcome: routed to REVIEW/no-text-layer/
# (it contains an embedded image, so it's never auto-OCR'd — see
# OcrValidation.gs's header comment).
test_no_ocr_only() {
  echo "=== no-ocr-only: isolates receipt-scanned-no-ocr.pdf for fast iteration ===" >&2
  local ts upload_name file_id
  ts="$(date +%s)"
  upload_name="TEST-no-ocr-${ts}.pdf"

  file_id=$(upload_fixture "receipt-scanned-no-ocr.pdf" "$upload_name")
  if [ -z "$file_id" ] || [ "$file_id" = "null" ]; then
    fail "${upload_name}: upload to INBOX failed"
    return
  fi
  echo "  uploaded ${upload_name} (id: ${file_id})" >&2

  verify_case "$upload_name" "review-no-text"

  echo "Note: this scenario doesn't clean up its OUTBOX artifact — inspect and" >&2
  echo "  remove it manually, or just undeploy this disposable test instance." >&2
}

case "$SCENARIO" in
  all) test_inbox_to_outbox; test_sanitize_fixtures ;;
  inbox-to-outbox) test_inbox_to_outbox ;;
  no-ocr-only) test_no_ocr_only ;;
  sanitize-fixtures) test_sanitize_fixtures ;;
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
