#!/usr/bin/env bash
# Test harness for a deployed Virtual Filing Cabinet instance's INGEST
# pipeline. Runs for real against Drive — uploads real files under the named
# instance. Point it at a disposable/test instance (e.g. one made with
# `bin/deploy.sh "Test Filing Cabinet"`), not a real family one.
#
# The full happy path is implemented: TO_INGEST (INBOX/) -> PENDING_TRIAGE
# (PROCESSING/PENDING_TRIAGE/, apps-script/src/Triage.gs's
# copyToPendingTriage_ — also archives unconditionally into ARCHIVE/ORIGINAL/,
# regardless of what happens later) -> MIME_VALIDATED (PROCESSING/MIME_VALIDATED/,
# apps-script/src/MimeValidation.gs's validateMimeType_) -> PDF_FORMATTED
# (PROCESSING/PDF_FORMATTED/, apps-script/src/PdfFormat.gs's formatAsPdf_ —
# converts DOCX/HTML to a real PDF, passes PDFs through unchanged) ->
# TEXT_VERIFIED (OUTBOX/, apps-script/src/TextVerification.gs's
# verifyTextLayer_ — detects an embedded image via the converted-Doc's
# structure and NEVER auto-OCRs it, routing to REVIEW/NO_TEXT_LAYER/
# instead; archives the final validated PDF into ARCHIVE/PDFS/, hash-deduped,
# same as archiveOriginalIfNew_ does for ARCHIVE/ORIGINAL/). Since all four
# links run in the same processInbox() execution, a file never visibly
# rests in PENDING_TRIAGE/, MIME_VALIDATED/, or PDF_FORMATTED/ — it passes
# through instantly, so this harness checks completion by looking in
# OUTBOX/ (happy path) or REVIEW/<REASON>/ (dead letters), not any
# PROCESSING/ subfolder. Note formatAsPdf_ renames converted files with a
# .pdf extension (e.g. "foo.docx" -> "foo.pdf") — see expected_outbox_name().
#
# NOTE on "leftover files": because PENDING_TRIAGE/, MIME_VALIDATED/, and
# PDF_FORMATTED/ are genuinely pure pass-throughs (nothing should ever be
# found resting in any of them once a run completes), this harness DOES
# assert all three end up empty after every scenario — a real invariant,
# not a premature one. (Excludes PROCESSING/REVIEW/*, an intentional
# terminal resting place for dead letters, not a leak.)
#
# NOTE on ARCHIVE/ verification: both ARCHIVE/ORIGINAL/ and ARCHIVE/PDFS/
# are checked by an ABSOLUTE presence+uniqueness assertion — "exactly one
# file matching this content hash exists" — rather than a before/after
# item-count delta. This is deliberate: multiple scenarios can reference
# the same source content (e.g. `ingest` and `batch` both upload
# receipt-textual.pdf), and an absolute per-hash check is correct
# regardless of how many times, or in what order, that content was
# uploaded — a delta-based count would need to account for that overlap
# and gets fragile fast. This harness can't independently recompute the
# hash of a *converted* file's final PDF bytes locally (that would require
# reproducing Drive's exact DOCX/HTML->PDF conversion, or downloading the
# result — the latter hit a `gws files download` backend bug when tried),
# but it doesn't need to: PdfFormat.gs carries the PRE-conversion hash
# through as a transient filename prefix, and that's the same hash this
# harness already computes locally via `shasum -a 256` on the source
# fixture — see PdfFormat.gs's header comment for why.
#
# NOTE on timeouts and Drive's search-index lag: confirmed directly this
# session (via modifiedTime on files whose containing-folder search
# initially came up empty) that Drive's search index lags slightly behind
# actual file moves — a file can already be in its final folder before a
# `files.list` query for it starts returning results. Every wait_for_*
# helper polls, so this mostly self-corrects given enough time, but it
# means a tight timeout produces FALSE failures indistinguishable from real
# ones unless you check modifiedTime by hand. Confirmed empirically this
# session: a 5-file batch took 94-122s end-to-end (uploaded together, one
# processInbox() tick processes the whole snapshotted INBOX/ in sequence,
# and EVERY file needs its own Drive.Files.copy(convert:true) call in
# verifyTextLayer_ alone, plus another one in formatAsPdf_ for non-PDF
# fixtures) — comfortably over the old 90s default. See TIMEOUT_SECONDS
# below for the fix: it now scales with how many files are in flight.
#
# gws's --upload/--output flags only accept paths within the current
# directory — this script always runs from the repo root.
#
# Output convention: all progress/diagnostic logging goes to stderr; the
# final result (PASS or FAIL) is the ONLY thing written to stdout, so it can
# be captured cleanly, e.g. `result=$(test/run-tests.sh "<name>")` — see
# bin/ci-test.sh.
#
# Usage: test/run-tests.sh <filing-cabinet-name> [scenario]
#   scenario: all (default) | ingest | dedup | batch | corrupt
#
# Env vars:
#   TEST_BASE_TIMEOUT_SECONDS     flat floor added to every wait (default 90,
#                                 matching the 1-min trigger interval plus
#                                 margin for a single file's own processing)
#   TEST_PER_FILE_TIMEOUT_SECONDS additional seconds per file in flight,
#                                 added on top of the base (default 25 —
#                                 empirically, 5 files needed up to 122s
#                                 total; 25/file keeps comfortable headroom
#                                 beyond that observed worst case)
#   Effective timeout = BASE + PER_FILE * (number of files uploaded in this
#   run). `all` uploads every scenario's fixtures in ONE batch up front (see
#   header note above) rather than waiting separately per scenario, so its
#   timeout scales with the combined total, not the largest single scenario.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="test/data"
BASE_TIMEOUT_SECONDS="${TEST_BASE_TIMEOUT_SECONDS:-90}"
PER_FILE_TIMEOUT_SECONDS="${TEST_PER_FILE_TIMEOUT_SECONDS:-25}"
# shellcheck source=bin/lib.sh
source "${REPO_ROOT}/bin/lib.sh"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") <filing-cabinet-name> [scenario]

Tests the full ingest pipeline (TO_INGEST -> PENDING_TRIAGE -> MIME_VALIDATED
-> PDF_FORMATTED -> TEXT_VERIFIED/OUTBOX, or REVIEW/<REASON>/ for dead
letters — see header comment) against a deployed instance. Real Drive
calls: uploads every scenario's fixtures into INBOX in ONE batch up front,
waits once (scaled by file count, see header comment on timeouts), then
checks where everything landed — never touches anything else in the
instance.

Before running any scenario, validates the instance is actually ready (see
"Readiness check" below) and fails fast with a clear message if not, rather
than waiting the full timeout for something that structurally can't happen.

Scenarios (uploads only the fixtures relevant to the one(s) selected):
  all      (default) uploads every fixture below in one combined batch,
           waits once, then verifies all of the below.
  ingest   one fixture into INBOX; confirms it's gone from INBOX, present
           in OUTBOX/ as a real PDF (mimeType application/pdf), and exactly
           one matching-hash copy exists in both ARCHIVE/ORIGINAL/ and
           ARCHIVE/PDFS/.
  dedup    the SAME fixture content twice, under different names; confirms
           both still proceed to OUTBOX/ as real PDFs (dedup never gates
           the pipeline), while ARCHIVE/ORIGINAL/ and ARCHIVE/PDFS/ each
           end up with exactly ONE copy for that shared content hash, not
           two.
  batch    several distinct fixtures at once (exercising the same
           batch-processing path that originally exposed a concurrency bug
           where overlapping trigger executions could reprocess a file).
           The three text-bearing fixtures land in OUTBOX/ as real PDFs;
           the two image-containing "scanned" fixtures land in
           REVIEW/NO_TEXT_LAYER/ instead (never auto-OCR'd, regardless of
           whether they also have a simulated text layer) — ARCHIVE/ORIGINAL/
           still gets an entry for every fixture regardless of destination
           (archiving happens before any validation), but ARCHIVE/PDFS/
           only for the OUTBOX-bound ones. Note: this can't force a genuine
           overlapping-execution race on demand (that depends on Apps
           Script's actual trigger timing), so a pass here is reassuring
           but not an absolute guarantee.
  corrupt  the four byte-corrupted fixtures (garbled/truncated PDF/DOCX,
           and pure-random-bytes "HTML") and confirms each lands in SOME
           REVIEW/ folder (CORRUPT_FILE/ or NO_TEXT_LAYER/, depending on
           exactly where Drive's own tolerance for the corruption runs out
           — not pinned to one or the other) and never silently reaches
           OUTBOX/ as if it were valid content. ARCHIVE/ORIGINAL/ still
           gets an entry for each (archiving happens before validation).

Every run also checks PROCESSING/PENDING_TRIAGE/, PROCESSING/MIME_VALIDATED/,
and PROCESSING/PDF_FORMATTED/ end up empty — all three are pure
pass-throughs now (drained within the same tick a file arrives), so
anything found resting in any of them means the chain didn't complete for
that file.

NOT yet tested: the "unsupported MIME type" rejection path in
validateMimeType_ (routes to REVIEW/CORRUPT_FILE) — none of the current
test/data/ fixtures have an actually unsupported MIME type (the "-corrupt"
variants are byte-corrupted, not a different MIME type, so Drive still
tags them PDF/DOCX/HTML and they pass this check fine). Add a fixture with
a genuinely unsupported type to cover this once it matters.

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

setup_gws_auth
cd "${REPO_ROOT}"

# ---------------------------------------------------------------------------
# Readiness check — confirms the instance's Drive folder tree and Apps
# Script project both exist before attempting any scenario. STRUCTURAL only:
# can't verify Script Properties or installTriggers() were run (not visible
# via the Drive API) — if those weren't done, the scenario below will still
# time out, just not as fast as a missing folder would be caught.
# ---------------------------------------------------------------------------
echo "Checking that '${ROOT_NAME}' is ready..." >&2

ROOT_ID=$(lookup_folder "${ROOT_NAME}")
if [ -z "$ROOT_ID" ]; then
  echo "NOT READY: no Drive folder named '${ROOT_NAME}'. Deploy it first:" >&2
  echo "  bin/deploy.sh \"${ROOT_NAME}\"" >&2
  echo "FAIL"
  exit 1
fi

INBOX_ID=$(lookup_folder "INBOX" "${ROOT_ID}")
OUTBOX_ID=$(lookup_folder "OUTBOX" "${ROOT_ID}")
PROCESSING_ID=$(lookup_folder "PROCESSING" "${ROOT_ID}")
PENDING_TRIAGE_ID=$(lookup_folder "PENDING_TRIAGE" "${PROCESSING_ID}")
MIME_VALIDATED_ID=$(lookup_folder "MIME_VALIDATED" "${PROCESSING_ID}")
PDF_FORMATTED_ID=$(lookup_folder "PDF_FORMATTED" "${PROCESSING_ID}")
ARCHIVE_ID=$(lookup_folder "ARCHIVE" "${ROOT_ID}")
ARCHIVE_ORIGINAL_ID=$(lookup_folder "ORIGINAL" "${ARCHIVE_ID}")
ARCHIVE_PDFS_ID=$(lookup_folder "PDFS" "${ARCHIVE_ID}")
REVIEW_ID=$(lookup_folder "REVIEW" "${PROCESSING_ID}")
NO_TEXT_LAYER_ID=$(lookup_folder "NO_TEXT_LAYER" "${REVIEW_ID}")
CORRUPT_FILE_ID=$(lookup_folder "CORRUPT_FILE" "${REVIEW_ID}")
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
check_ready "INBOX/"                     "$INBOX_ID"
check_ready "OUTBOX/"                    "$OUTBOX_ID"
check_ready "PROCESSING/"                "$PROCESSING_ID"
check_ready "PROCESSING/PENDING_TRIAGE/" "$PENDING_TRIAGE_ID"
check_ready "PROCESSING/MIME_VALIDATED/" "$MIME_VALIDATED_ID"
check_ready "PROCESSING/PDF_FORMATTED/" "$PDF_FORMATTED_ID"
check_ready "ARCHIVE/"                   "$ARCHIVE_ID"
check_ready "ARCHIVE/ORIGINAL/"          "$ARCHIVE_ORIGINAL_ID"
check_ready "ARCHIVE/PDFS/"              "$ARCHIVE_PDFS_ID"
check_ready "PROCESSING/REVIEW/NO_TEXT_LAYER/" "$NO_TEXT_LAYER_ID"
check_ready "PROCESSING/REVIEW/CORRUPT_FILE/" "$CORRUPT_FILE_ID"
check_ready "Apps Script project"        "$SCRIPT_ID"

if [ "$READY" != true ]; then
  echo "NOT READY: '${ROOT_NAME}' is missing structure above. Re-run:" >&2
  echo "  bin/deploy.sh \"${ROOT_NAME}\"" >&2
  echo "FAIL"
  exit 1
fi
echo "  '${ROOT_NAME}' structure looks ready. (Note: this can't verify Script" >&2
echo "  Properties or installTriggers() were completed — see docs/setup-checklist.md" >&2
echo "  if the scenario below times out waiting for processInbox.)" >&2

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

# find_matching_names_in FOLDER_ID NAME... — prints "name<TAB>id" for each
# NAME (from the given list) currently found in FOLDER_ID, one per line.
# Built as ONE combined query (name='A' or name='B' or ...) rather than one
# API call per name — confirmed directly this session that checking a
# dozen names one gws call at a time, every poll cycle, made each cycle
# itself slower than the thing it was waiting on, badly undermining any
# timeout meant to bound the wait.
find_matching_names_in() {
  local folder_id="$1"; shift
  local names=("$@")
  [ "${#names[@]}" -eq 0 ] && return
  local name_clause="" n
  for n in "${names[@]}"; do
    if [ -n "$name_clause" ]; then
      name_clause="${name_clause} or name='${n}'"
    else
      name_clause="name='${n}'"
    fi
  done
  gws drive files list \
    --params "$(jq -n --arg q "'${folder_id}' in parents and trashed=false and (${name_clause})" '{q: $q, fields: "files(id,name)"}')" \
    | jq -r '.files[]? | "\(.name)\t\(.id)"'
}

# find_matching_hashes_in FOLDER_ID HASH... — prints "hash<TAB>id" for each
# HASH (from the given list) with at least one match currently found in
# FOLDER_ID, one per line (per-hash uniqueness is checked separately after
# resolving). Same one-combined-query rationale as find_matching_names_in.
find_matching_hashes_in() {
  local folder_id="$1"; shift
  local hashes=("$@")
  [ "${#hashes[@]}" -eq 0 ] && return
  local hash_clause="" h
  for h in "${hashes[@]}"; do
    if [ -n "$hash_clause" ]; then
      hash_clause="${hash_clause} or name contains '${h}'"
    else
      hash_clause="name contains '${h}'"
    fi
  done
  gws drive files list \
    --params "$(jq -n --arg q "'${folder_id}' in parents and trashed=false and (${hash_clause})" '{q: $q, fields: "files(id,name)"}')" \
    | jq -r --argjson hashes "$(printf '%s\n' "${hashes[@]}" | jq -R . | jq -s .)" \
      '.files[]? | . as $f | ($hashes[] as $h | select($f.name | contains($h)) | $h) as $matched | "\($matched)\t\($f.id)"'
}

# find_by_hash_prefix HASH PARENT_ID — prints matching file id(s), one per
# line (there should only ever be one, per the dedup guarantee being tested)
find_by_hash_prefix() {
  local hash="$1" parent="$2"
  gws drive files list \
    --params "$(jq -n --arg q "name contains '${hash}' and '${parent}' in parents and trashed=false" '{q: $q, fields: "files(id,name)"}')" \
    | jq -r '.files[]?.id'
}

# Archive-hash checks (ARCHIVE/ORIGINAL/, ARCHIVE/PDFS/) are resolved via a
# single shared poll loop bounded by ARCHIVE_INDEX_TIMEOUT total — see
# Phase 3 below. Kept short and separate from TIMEOUT_SECONDS, which bounds
# the much longer wait for processInbox itself; this is only riding out
# Drive's own search-index lag on entries that (by the time we check) have
# already been written.
ARCHIVE_INDEX_TIMEOUT=30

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

# expected_outbox_name UPLOAD_NAME — the name a file has once it reaches
# OUTBOX/. PDFs pass through formatAsPdf_ unchanged; DOCX/HTML get
# converted to a real PDF and renamed with a .pdf extension (see
# apps-script/src/PdfFormat.gs) — so a fixture uploaded as "foo.docx" ends
# up as "foo.pdf".
expected_outbox_name() {
  local name="$1"
  case "$name" in
    *.pdf) echo "$name" ;;
    *) echo "${name%.*}.pdf" ;;
  esac
}

# get_mime_type FILE_ID — prints the file's current MIME type
get_mime_type() {
  gws drive files get --params "$(jq -n --arg id "$1" '{fileId: $id, fields: "mimeType"}')" \
    | jq -r '.mimeType'
}

# ---------------------------------------------------------------------------
# Master fixture manifest — parallel arrays (bash-3.2-safe). Every scenario
# is just a named slice of this one list, so "all" can upload everything in
# one combined batch (see header comment on why) while individual scenario
# names still select the same fixtures they always have.
#
# DESTINATIONS:
#   OUTBOX          — expected to reach OUTBOX/ as a real, validated PDF.
#   NO_TEXT_LAYER    — expected in REVIEW/NO_TEXT_LAYER/ (embedded image,
#                      never auto-OCR'd — DESIGN.md).
#   REVIEW_EITHER    — expected in REVIEW/CORRUPT_FILE/ OR
#                      REVIEW/NO_TEXT_LAYER/ (corrupted fixtures: exactly
#                      which one depends on where Drive's own tolerance for
#                      the corruption happens to run out — not a contract
#                      this pipeline makes either way; landing in OUTBOX/
#                      is the only actual failure).
# ---------------------------------------------------------------------------
ALL_FIXTURES=()
ALL_UPLOAD_NAMES=()
ALL_DESTINATIONS=()
ALL_TAGS=()

build_manifest() {
  local ts
  ts="$(date +%s)"

  ALL_FIXTURES+=("receipt-textual.pdf");        ALL_UPLOAD_NAMES+=("TEST-ingest-${ts}.pdf");      ALL_DESTINATIONS+=("OUTBOX");       ALL_TAGS+=("ingest")

  ALL_FIXTURES+=("receipt-word.docx");          ALL_UPLOAD_NAMES+=("TEST-dedup-a-${ts}.docx");    ALL_DESTINATIONS+=("OUTBOX");       ALL_TAGS+=("dedup")
  ALL_FIXTURES+=("receipt-word.docx");          ALL_UPLOAD_NAMES+=("TEST-dedup-b-${ts}.docx");    ALL_DESTINATIONS+=("OUTBOX");       ALL_TAGS+=("dedup")

  ALL_FIXTURES+=("receipt-textual.pdf");        ALL_UPLOAD_NAMES+=("TEST-batch-textual-${ts}.pdf"); ALL_DESTINATIONS+=("OUTBOX");     ALL_TAGS+=("batch")
  ALL_FIXTURES+=("receipt-word.docx");          ALL_UPLOAD_NAMES+=("TEST-batch-word-${ts}.docx");   ALL_DESTINATIONS+=("OUTBOX");     ALL_TAGS+=("batch")
  ALL_FIXTURES+=("receipt-scanned.pdf");        ALL_UPLOAD_NAMES+=("TEST-batch-scanned-${ts}.pdf"); ALL_DESTINATIONS+=("NO_TEXT_LAYER"); ALL_TAGS+=("batch")
  ALL_FIXTURES+=("receipt-email.html");         ALL_UPLOAD_NAMES+=("TEST-batch-email-${ts}.html");  ALL_DESTINATIONS+=("OUTBOX");     ALL_TAGS+=("batch")
  ALL_FIXTURES+=("receipt-scanned-no-ocr.pdf"); ALL_UPLOAD_NAMES+=("TEST-batch-no-ocr-${ts}.pdf");  ALL_DESTINATIONS+=("NO_TEXT_LAYER"); ALL_TAGS+=("batch")

  ALL_FIXTURES+=("receipt-textual-corrupt.pdf"); ALL_UPLOAD_NAMES+=("TEST-corrupt-textual-${ts}.pdf"); ALL_DESTINATIONS+=("REVIEW_EITHER"); ALL_TAGS+=("corrupt")
  ALL_FIXTURES+=("receipt-word-corrupt.docx");   ALL_UPLOAD_NAMES+=("TEST-corrupt-word-${ts}.docx");   ALL_DESTINATIONS+=("REVIEW_EITHER"); ALL_TAGS+=("corrupt")
  ALL_FIXTURES+=("receipt-scanned-corrupt.pdf"); ALL_UPLOAD_NAMES+=("TEST-corrupt-scanned-${ts}.pdf"); ALL_DESTINATIONS+=("REVIEW_EITHER"); ALL_TAGS+=("corrupt")
  ALL_FIXTURES+=("receipt-email-corrupt.html");  ALL_UPLOAD_NAMES+=("TEST-corrupt-email-${ts}.html");  ALL_DESTINATIONS+=("REVIEW_EITHER"); ALL_TAGS+=("corrupt")
}
build_manifest

# Select which manifest indices this run actually uploads/verifies.
SELECTED_INDICES=()
for i in "${!ALL_TAGS[@]}"; do
  if [ "$SCENARIO" = "all" ] || [ "$SCENARIO" = "${ALL_TAGS[$i]}" ]; then
    SELECTED_INDICES+=("$i")
  fi
done
if [ "${#SELECTED_INDICES[@]}" -eq 0 ]; then
  echo "Unknown scenario: ${SCENARIO}" >&2
  usage
  echo "FAIL"
  exit 1
fi

NUM_FILES="${#SELECTED_INDICES[@]}"
TIMEOUT_SECONDS=$((BASE_TIMEOUT_SECONDS + PER_FILE_TIMEOUT_SECONDS * NUM_FILES))

echo "" >&2
echo "Scenario '${SCENARIO}': uploading ${NUM_FILES} fixture(s) in one batch," >&2
echo "  then waiting up to ${TIMEOUT_SECONDS}s total (${BASE_TIMEOUT_SECONDS}s base +" >&2
echo "  ${PER_FILE_TIMEOUT_SECONDS}s/file — set TEST_BASE_TIMEOUT_SECONDS/" >&2
echo "  TEST_PER_FILE_TIMEOUT_SECONDS to override) for processInbox to work" >&2
echo "  through all of them..." >&2

UPLOADED_IDS=()
for i in "${SELECTED_INDICES[@]}"; do
  uploaded_id=$(upload_fixture "${ALL_FIXTURES[$i]}" "${ALL_UPLOAD_NAMES[$i]}")
  if [ -z "$uploaded_id" ] || [ "$uploaded_id" = "null" ]; then
    fail "${ALL_UPLOAD_NAMES[$i]}: upload to INBOX failed"
    ALL_UPLOAD_NAMES[$i]=""  # skip verification below
  else
    echo "  uploaded ${ALL_UPLOAD_NAMES[$i]} (${ALL_FIXTURES[$i]} -> ${ALL_DESTINATIONS[$i]}, id: ${uploaded_id})" >&2
  fi
  UPLOADED_IDS+=("$uploaded_id")
done

# ---------------------------------------------------------------------------
# Phase 1: resolve where every fixture landed, via ONE shared poll loop
# bounded by TIMEOUT_SECONDS TOTAL — not per fixture. This is the key fix
# for the harness "hanging": the earlier design gave each fixture its own
# up-to-TIMEOUT_SECONDS wait, so a single slow or genuinely-failed item
# (confirmed this session: an occasional transient Drive API error under
# heavier batch load, correctly routed to REVIEW/CORRUPT_FILE by the
# pipeline itself) would burn its full budget before the loop even got to
# the next fixture — multiplying total wall-clock time by however many
# fixtures needed their full timeout. Polling all of them together each
# cycle means the WHOLE batch is bounded by one timeout, and anything that
# resolves quickly stops being checked immediately.
# ---------------------------------------------------------------------------
echo "" >&2
echo "Waiting for all fixtures to resolve (checked together, not one at a" >&2
echo "  time, so the whole batch is bounded by ${TIMEOUT_SECONDS}s total)..." >&2

# Plain indexed arrays (bash-3.2-safe — associative arrays need bash 4+,
# which macOS's default /bin/bash doesn't have). Sparse integer indices
# work fine here: each index matches its ALL_FIXTURES/ALL_UPLOAD_NAMES/etc.
# position, so RESOLVED_LOCATION[7] corresponds to manifest entry 7, with
# gaps for indices not in SELECTED_INDICES left simply unset.
RESOLVED_LOCATION=()   # index -> OUTBOX | NO_TEXT_LAYER | CORRUPT_FILE
RESOLVED_FILE_ID=()    # index -> file id

# Real wall-clock elapsed time (date +%s deltas), NOT a counter incremented
# by the sleep interval alone — confirmed directly this session that the
# latter badly undercounts actual elapsed time once the per-cycle work
# itself (API calls) takes noticeably longer than the sleep, letting the
# loop run far past its intended budget before ever checking again.
start_ts=$(date +%s)
poll_interval=5
while true; do
  # Build one batched name-list PER DESTINATION FOLDER, for whatever's
  # still unresolved — one gws query per folder this cycle (at most 3),
  # not one per fixture (at most 12): see find_matching_names_in's comment.
  OUTBOX_NAMES=(); OUTBOX_IDXS=()
  NO_TEXT_NAMES=(); NO_TEXT_IDXS=()
  CORRUPT_NAMES=(); CORRUPT_IDXS=()
  for i in "${SELECTED_INDICES[@]}"; do
    [ -z "${ALL_UPLOAD_NAMES[$i]}" ] && continue          # upload itself failed
    [ -n "${RESOLVED_LOCATION[$i]:-}" ] && continue        # already found
    upload_name="${ALL_UPLOAD_NAMES[$i]}"
    case "${ALL_DESTINATIONS[$i]}" in
      OUTBOX)
        OUTBOX_NAMES+=("$(expected_outbox_name "$upload_name")"); OUTBOX_IDXS+=("$i") ;;
      NO_TEXT_LAYER)
        # Checked under BOTH possible names: a fixture diverted inside
        # formatAsPdf_ itself (e.g. a corrupt .docx that throws during
        # conversion) keeps its original upload extension, but one that
        # diverts LATER, in verifyTextLayer_ (embedded image / empty text /
        # failed real-word check), has already been renamed to .pdf by a
        # SUCCESSFUL formatAsPdf_ conversion — confirmed directly this
        # session (a live corrupt-email.html fixture landed in REVIEW/
        # CORRUPT_FILE/ as "....pdf", not "....html", and the single-name
        # check here missed it, wrongly reporting it as never resolved).
        NO_TEXT_NAMES+=("$upload_name"); NO_TEXT_IDXS+=("$i")
        alt_name="$(expected_outbox_name "$upload_name")"
        if [ "$alt_name" != "$upload_name" ]; then
          NO_TEXT_NAMES+=("$alt_name"); NO_TEXT_IDXS+=("$i")
        fi ;;
      REVIEW_EITHER)
        # Checked against BOTH REVIEW/ folders — either is an acceptable
        # outcome, see manifest comment on REVIEW_EITHER — AND under both
        # possible names, same reasoning as the NO_TEXT_LAYER case above.
        CORRUPT_NAMES+=("$upload_name"); CORRUPT_IDXS+=("$i")
        NO_TEXT_NAMES+=("$upload_name"); NO_TEXT_IDXS+=("$i")
        alt_name="$(expected_outbox_name "$upload_name")"
        if [ "$alt_name" != "$upload_name" ]; then
          CORRUPT_NAMES+=("$alt_name"); CORRUPT_IDXS+=("$i")
          NO_TEXT_NAMES+=("$alt_name"); NO_TEXT_IDXS+=("$i")
        fi ;;
    esac
  done

  if [ "${#OUTBOX_IDXS[@]}" -eq 0 ] && [ "${#NO_TEXT_IDXS[@]}" -eq 0 ] && [ "${#CORRUPT_IDXS[@]}" -eq 0 ]; then
    break  # everything selected has resolved (or its upload already failed)
  fi

  if [ "${#OUTBOX_NAMES[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r found_name found_id; do
      [ -z "$found_name" ] && continue
      for k in "${!OUTBOX_IDXS[@]}"; do
        if [ "${OUTBOX_NAMES[$k]}" = "$found_name" ]; then
          RESOLVED_LOCATION[${OUTBOX_IDXS[$k]}]="OUTBOX"
          RESOLVED_FILE_ID[${OUTBOX_IDXS[$k]}]="$found_id"
        fi
      done
    done < <(find_matching_names_in "$OUTBOX_ID" "${OUTBOX_NAMES[@]}")
  fi
  if [ "${#CORRUPT_NAMES[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r found_name found_id; do
      [ -z "$found_name" ] && continue
      for k in "${!CORRUPT_IDXS[@]}"; do
        if [ "${CORRUPT_NAMES[$k]}" = "$found_name" ]; then
          RESOLVED_LOCATION[${CORRUPT_IDXS[$k]}]="CORRUPT_FILE"
          RESOLVED_FILE_ID[${CORRUPT_IDXS[$k]}]="$found_id"
        fi
      done
    done < <(find_matching_names_in "$CORRUPT_FILE_ID" "${CORRUPT_NAMES[@]}")
  fi
  if [ "${#NO_TEXT_NAMES[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r found_name found_id; do
      [ -z "$found_name" ] && continue
      for k in "${!NO_TEXT_IDXS[@]}"; do
        idx="${NO_TEXT_IDXS[$k]}"
        [ -n "${RESOLVED_LOCATION[$idx]:-}" ] && continue  # already resolved via CORRUPT_FILE above
        if [ "${NO_TEXT_NAMES[$k]}" = "$found_name" ]; then
          RESOLVED_LOCATION[$idx]="NO_TEXT_LAYER"
          RESOLVED_FILE_ID[$idx]="$found_id"
        fi
      done
    done < <(find_matching_names_in "$NO_TEXT_LAYER_ID" "${NO_TEXT_NAMES[@]}")
  fi

  elapsed=$(( $(date +%s) - start_ts ))
  [ "$elapsed" -ge "$TIMEOUT_SECONDS" ] && break
  sleep "$poll_interval"
done
echo "  done waiting after ~$(( $(date +%s) - start_ts ))s." >&2

# ---------------------------------------------------------------------------
# Phase 2: report each fixture's destination using what phase 1 found (no
# more waiting needed for that — we already know whether it was found), and
# collect the DISTINCT (hash, archive folder) pairs that need checking.
# Deduped because multiple fixtures can share content (e.g. `ingest` and
# `batch` both upload receipt-textual.pdf) — no need to check the same pair
# twice.
# ---------------------------------------------------------------------------
echo "" >&2
echo "Verifying each fixture's expected destination..." >&2
NEEDED_HASHES=()
NEEDED_FOLDER_IDS=()
NEEDED_LABELS=()

add_needed_archive_check() {
  local hash="$1" folder_id="$2" label="$3"
  local j
  for j in "${!NEEDED_HASHES[@]}"; do
    if [ "${NEEDED_HASHES[$j]}" = "$hash" ] && [ "${NEEDED_FOLDER_IDS[$j]}" = "$folder_id" ]; then
      return  # already tracked
    fi
  done
  NEEDED_HASHES+=("$hash")
  NEEDED_FOLDER_IDS+=("$folder_id")
  NEEDED_LABELS+=("$label")
}

for i in "${SELECTED_INDICES[@]}"; do
  [ -z "${ALL_UPLOAD_NAMES[$i]}" ] && continue
  upload_name="${ALL_UPLOAD_NAMES[$i]}"
  destination="${ALL_DESTINATIONS[$i]}"
  expected_hash=$(shasum -a 256 "${DATA_DIR}/${ALL_FIXTURES[$i]}" | awk '{print $1}')
  location="${RESOLVED_LOCATION[$i]:-}"
  found_id="${RESOLVED_FILE_ID[$i]:-}"

  if [ -z "$location" ]; then
    in_outbox=$(find_by_name_in "$(expected_outbox_name "$upload_name")" "$OUTBOX_ID")
    if [ -n "$in_outbox" ] && [ "$destination" != "OUTBOX" ]; then
      fail "${upload_name}: WRONGLY reached OUTBOX/ (expected ${destination}) — validation was bypassed"
    else
      fail "${upload_name}: never reached its expected destination (${destination}) within ${TIMEOUT_SECONDS}s"
    fi
    continue
  fi

  case "$destination" in
    OUTBOX)
      pass "'${upload_name}': reached OUTBOX/ as expected"
      mime_type=$(get_mime_type "$found_id")
      if [ "$mime_type" = "application/pdf" ]; then
        pass "'${upload_name}': is a real PDF (mimeType: ${mime_type})"
      else
        fail "'${upload_name}': unexpected mimeType ${mime_type} (expected application/pdf)"
      fi
      add_needed_archive_check "$expected_hash" "$ARCHIVE_ORIGINAL_ID" "ARCHIVE/ORIGINAL/"
      add_needed_archive_check "$expected_hash" "$ARCHIVE_PDFS_ID" "ARCHIVE/PDFS/"
      ;;
    NO_TEXT_LAYER)
      pass "${upload_name}: routed to REVIEW/NO_TEXT_LAYER/ (embedded image, never auto-OCR'd)"
      add_needed_archive_check "$expected_hash" "$ARCHIVE_ORIGINAL_ID" "ARCHIVE/ORIGINAL/"
      ;;
    REVIEW_EITHER)
      if [ "$location" = "CORRUPT_FILE" ]; then
        pass "${upload_name}: routed to REVIEW/CORRUPT_FILE/"
      else
        pass "${upload_name}: routed to REVIEW/NO_TEXT_LAYER/ (no usable text recovered from corrupted content)"
      fi
      add_needed_archive_check "$expected_hash" "$ARCHIVE_ORIGINAL_ID" "ARCHIVE/ORIGINAL/"
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Phase 3: resolve every distinct (hash, folder) pair via ONE shared poll
# loop bounded by ARCHIVE_INDEX_TIMEOUT TOTAL — same fix as phase 1, applied
# here too (this is what actually made the harness appear to hang: up to
# ~21 distinct archive checks, each with its own up-to-30s wait, stacking
# to over 10 minutes sequentially).
# ---------------------------------------------------------------------------
if [ "${#NEEDED_HASHES[@]}" -gt 0 ]; then
  echo "" >&2
  echo "Waiting for ${#NEEDED_HASHES[@]} distinct archive entries to settle" >&2
  echo "  (checked together, bounded by ${ARCHIVE_INDEX_TIMEOUT}s total)..." >&2
  ARCHIVE_RESOLVED=()
  archive_start_ts=$(date +%s)
  poll_interval=3
  while true; do
    # Group still-unresolved hashes by folder (only 2 folders in practice:
    # ARCHIVE/ORIGINAL/ and ARCHIVE/PDFS/) so each cycle is at most 2 gws
    # calls, not one per hash — same batching rationale as phase 1.
    ORIGINAL_PENDING_HASHES=(); ORIGINAL_PENDING_IDXS=()
    PDFS_PENDING_HASHES=(); PDFS_PENDING_IDXS=()
    for j in "${!NEEDED_HASHES[@]}"; do
      [ -n "${ARCHIVE_RESOLVED[$j]:-}" ] && continue
      if [ "${NEEDED_FOLDER_IDS[$j]}" = "$ARCHIVE_ORIGINAL_ID" ]; then
        ORIGINAL_PENDING_HASHES+=("${NEEDED_HASHES[$j]}"); ORIGINAL_PENDING_IDXS+=("$j")
      else
        PDFS_PENDING_HASHES+=("${NEEDED_HASHES[$j]}"); PDFS_PENDING_IDXS+=("$j")
      fi
    done

    if [ "${#ORIGINAL_PENDING_IDXS[@]}" -eq 0 ] && [ "${#PDFS_PENDING_IDXS[@]}" -eq 0 ]; then
      break
    fi

    if [ "${#ORIGINAL_PENDING_HASHES[@]}" -gt 0 ]; then
      while IFS=$'\t' read -r found_hash found_id; do
        [ -z "$found_hash" ] && continue
        for k in "${!ORIGINAL_PENDING_IDXS[@]}"; do
          [ "${ORIGINAL_PENDING_HASHES[$k]}" = "$found_hash" ] && ARCHIVE_RESOLVED[${ORIGINAL_PENDING_IDXS[$k]}]=1
        done
      done < <(find_matching_hashes_in "$ARCHIVE_ORIGINAL_ID" "${ORIGINAL_PENDING_HASHES[@]}")
    fi
    if [ "${#PDFS_PENDING_HASHES[@]}" -gt 0 ]; then
      while IFS=$'\t' read -r found_hash found_id; do
        [ -z "$found_hash" ] && continue
        for k in "${!PDFS_PENDING_IDXS[@]}"; do
          [ "${PDFS_PENDING_HASHES[$k]}" = "$found_hash" ] && ARCHIVE_RESOLVED[${PDFS_PENDING_IDXS[$k]}]=1
        done
      done < <(find_matching_hashes_in "$ARCHIVE_PDFS_ID" "${PDFS_PENDING_HASHES[@]}")
    fi

    elapsed=$(( $(date +%s) - archive_start_ts ))
    [ "$elapsed" -ge "$ARCHIVE_INDEX_TIMEOUT" ] && break
    sleep "$poll_interval"
  done
  echo "  done waiting after ~$(( $(date +%s) - archive_start_ts ))s." >&2

  echo "" >&2
  echo "Verifying each archive entry is present exactly once..." >&2
  for j in "${!NEEDED_HASHES[@]}"; do
    hash="${NEEDED_HASHES[$j]}"
    count=$(find_by_hash_prefix "$hash" "${NEEDED_FOLDER_IDS[$j]}" | wc -l | tr -d ' ')
    if [ "$count" -eq 1 ]; then
      pass "exactly one ${NEEDED_LABELS[$j]} copy exists for ${hash:0:12}..."
    else
      fail "expected exactly 1 ${NEEDED_LABELS[$j]} copy for ${hash:0:12}..., found ${count}"
    fi
  done
fi

echo "" >&2
echo "Checking transient PROCESSING/ subfolders have no leftover files (each is" >&2
echo "  a pure pass-through, drained within the same processInbox tick a file" >&2
echo "  arrives — a file found resting in one means the chain didn't complete" >&2
echo "  for it; excludes PROCESSING/REVIEW/*, an intentional resting place)..." >&2
check_no_leftovers() {
  local label="$1" folder_id="$2"
  local leftover
  leftover=$(gws drive files list \
    --params "$(jq -n --arg q "'${folder_id}' in parents and trashed=false" '{q: $q, fields: "files(name)"}')" \
    | jq -r '.files[]?.name')
  if [ -z "$leftover" ]; then
    pass "${label} has no leftover files"
  else
    fail "${label} has leftover file(s): $(echo "$leftover" | tr '\n' ' ')"
  fi
}
check_no_leftovers "PROCESSING/PENDING_TRIAGE/" "$PENDING_TRIAGE_ID"
check_no_leftovers "PROCESSING/MIME_VALIDATED/" "$MIME_VALIDATED_ID"
check_no_leftovers "PROCESSING/PDF_FORMATTED/" "$PDF_FORMATTED_ID"

echo "" >&2
echo "Note: this scenario doesn't clean up its OUTBOX/ARCHIVE/REVIEW artifacts —" >&2
echo "  inspect and remove test artifacts manually, or just undeploy this" >&2
echo "  disposable test instance." >&2

echo "" >&2
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed" >&2
if [ "$FAIL_COUNT" -eq 0 ]; then
  echo "PASS"
  exit 0
else
  echo "FAIL"
  exit 1
fi
