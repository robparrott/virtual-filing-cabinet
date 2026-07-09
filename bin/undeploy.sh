#!/usr/bin/env bash
# Tears down a Virtual Filing Cabinet instance: its Drive folder tree and its
# Apps Script project. Counterpart to bin/deploy.sh — see DESIGN.md "Single
# Deploy/Undeploy Process". Always does live Drive lookups by name (does not
# depend on local .deploy-state/ existing), so it can find and remove an
# instance even from a fresh checkout that never ran deploy.sh itself.
#
# Data safety: ARCHIVE/, INBOX/, OUTBOX/, and everything under PROCESSING/
# (PENDING_TRIAGE/, MIME_VALIDATED/, PDF_FORMATTED/, plus its REVIEW/*
# subfolders — nothing filed or fully resolved yet) is preserved by
# flattening every file (recursively, no subfolder hierarchy kept) into a
# new "<name> ARCHIVE backup <timestamp>" folder at Drive root. Only
# CABINET/ — the classified, renamed view, a disposable/regenerable
# derivative of ARCHIVE per DESIGN.md — is discarded along with the rest
# of the instance. Everything removed is trashed (Drive's recoverable
# Trash), never a permanent delete.
#
# Usage: bin/undeploy.sh <filing-cabinet-name>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=bin/lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [-y|--yes] <filing-cabinet-name>

Tears down a Filing Cabinet instance:
  - Preserves ARCHIVE/, INBOX/, OUTBOX/, and everything under PROCESSING/
    (PENDING_TRIAGE/, MIME_VALIDATED/, PDF_FORMATTED/, REVIEW/*) by moving
    every file, recursively, into a new flat folder "<name> ARCHIVE backup
    <timestamp>" at Drive root — no subfolder hierarchy, just all the
    files together.
  - Trashes (recoverable, not a permanent delete) CABINET/, the rest of the
    instance's folder tree, and its Apps Script project.

Only ever affects the named instance — see DESIGN.md "Instances are
self-contained".

-y/--yes skips the confirmation prompt (for scripted/CI use — see
bin/ci-test.sh). Only skip it if you're sure about what's in ARCHIVE/CABINET.

Example:
  $(basename "$0") "My Virtual Filing Cabinet"
EOF
}

ASSUME_YES=false
ARGS=()
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=true ;;
    -h|--help) usage; exit 1 ;;
    *) ARGS+=("$arg") ;;
  esac
done

if [ "${#ARGS[@]}" -ne 1 ]; then
  usage
  exit 1
fi

ROOT_NAME="${ARGS[0]}"
SLUG="$(slugify "${ROOT_NAME}")"
STATE_DIR="${REPO_ROOT}/.deploy-state/${SLUG}"

require_cmd gws "install: npm install -g @googleworkspace/cli (or brew install googleworkspace-cli)"
require_cmd gcloud "install: https://cloud.google.com/sdk/docs/install"
require_cmd jq "install via your package manager, e.g. brew install jq"

setup_gws_auth

# ---------------------------------------------------------------------------
# Resolve the instance's folders and Apps Script project, live — always by
# name/parent lookup, never by trusting local state, so this works even if
# .deploy-state/ was never populated (e.g. a fresh checkout).
# ---------------------------------------------------------------------------
ROOT_ID=$(lookup_folder "${ROOT_NAME}")
if [ -z "$ROOT_ID" ]; then
  echo "No Drive folder named '${ROOT_NAME}' found at Drive root — nothing to undeploy." >&2
  exit 0
fi

PROCESSING_ID=$(lookup_folder "PROCESSING" "${ROOT_ID}")
PENDING_TRIAGE_ID=$(lookup_folder "PENDING_TRIAGE" "${PROCESSING_ID}")
MIME_VALIDATED_ID=$(lookup_folder "MIME_VALIDATED" "${PROCESSING_ID}")
PDF_FORMATTED_ID=$(lookup_folder "PDF_FORMATTED" "${PROCESSING_ID}")
REVIEW_ID=$(lookup_folder "REVIEW" "${PROCESSING_ID}")
NO_TEXT_LAYER_ID=$(lookup_folder "NO_TEXT_LAYER" "${REVIEW_ID}")
CORRUPT_FILE_ID=$(lookup_folder "CORRUPT_FILE" "${REVIEW_ID}")
CLASSIFICATION_FAILED_ID=$(lookup_folder "CLASSIFICATION_FAILED" "${REVIEW_ID}")
PENDING_APPROVAL_ID=$(lookup_folder "PENDING_APPROVAL" "${REVIEW_ID}")
INBOX_ID=$(lookup_folder "INBOX" "${ROOT_ID}")
OUTBOX_ID=$(lookup_folder "OUTBOX" "${ROOT_ID}")
ARCHIVE_ID=$(lookup_folder "ARCHIVE" "${ROOT_ID}")
ARCHIVE_ORIGINAL_ID=$(lookup_folder "ORIGINAL" "${ARCHIVE_ID}")
ARCHIVE_PDFS_ID=$(lookup_folder "PDFS" "${ARCHIVE_ID}")
CABINET_ID=$(lookup_folder "CABINET" "${ROOT_ID}")

# The Apps Script project's Drive file is a *script*, not a folder — deploy.sh
# reparents it inside ROOT_ID on creation, so it's findable the same way as
# everything else here, no local .clasp.json needed.
SCRIPT_QUERY="mimeType='application/vnd.google-apps.script' and '${ROOT_ID}' in parents and trashed=false"
SCRIPT_ID=$(gws drive files list \
  --params "$(jq -n --arg q "$SCRIPT_QUERY" '{q: $q, fields: "files(id)"}')" \
  | jq -r '.files[0].id // empty')

# count_files FOLDER_ID — direct children only (a summary count, not exact
# for PENDING_APPROVAL/'s nested Category/.../Year/ structure, but good
# enough to inform the confirmation prompt).
count_files() {
  local folder="$1"
  [ -z "$folder" ] && { echo 0; return; }
  gws drive files list \
    --params "$(jq -n --arg q "'${folder}' in parents and trashed=false" '{q: $q, fields: "files(id)"}')" \
    | jq '.files | length'
}

ARCHIVE_COUNT=$(( $(count_files "${ARCHIVE_ID}") + $(count_files "${ARCHIVE_ORIGINAL_ID}") + $(count_files "${ARCHIVE_PDFS_ID}") ))
INBOX_COUNT=$(count_files "${INBOX_ID}")
OUTBOX_COUNT=$(count_files "${OUTBOX_ID}")
PENDING_TRIAGE_COUNT=$(count_files "${PENDING_TRIAGE_ID}")
MIME_VALIDATED_COUNT=$(count_files "${MIME_VALIDATED_ID}")
PDF_FORMATTED_COUNT=$(count_files "${PDF_FORMATTED_ID}")
REVIEW_COUNT=$(( $(count_files "${NO_TEXT_LAYER_ID}") + $(count_files "${CORRUPT_FILE_ID}") + $(count_files "${CLASSIFICATION_FAILED_ID}") + $(count_files "${PENDING_APPROVAL_ID}") ))
CABINET_COUNT=$(count_files "${CABINET_ID}")

TIMESTAMP="$(date +%Y-%m-%d_%H%M%S)"
BACKUP_NAME="${ROOT_NAME} ARCHIVE backup ${TIMESTAMP}"

cat >&2 <<EOF
About to undeploy '${ROOT_NAME}' (id: ${ROOT_ID}):

  Will preserve (moved into a new flat folder at Drive root, "${BACKUP_NAME}"):
    ARCHIVE/                        ~${ARCHIVE_COUNT} item(s)
    INBOX/                          ~${INBOX_COUNT} item(s)
    OUTBOX/                         ~${OUTBOX_COUNT} item(s)
    PROCESSING/PENDING_TRIAGE/      ~${PENDING_TRIAGE_COUNT} item(s)
    PROCESSING/MIME_VALIDATED/      ~${MIME_VALIDATED_COUNT} item(s)
    PROCESSING/PDF_FORMATTED/       ~${PDF_FORMATTED_COUNT} item(s)
    PROCESSING/REVIEW/* (all four)  ~${REVIEW_COUNT} item(s)

  Will trash (Drive Trash, recoverable — not a permanent delete):
    CABINET/                        ~${CABINET_COUNT} item(s) — disposable/regenerable, see DESIGN.md
    The rest of '${ROOT_NAME}''s folder tree
    Its Apps Script project$([ -z "$SCRIPT_ID" ] && echo " (not found — may already be gone)")
EOF

if [ "$ASSUME_YES" = true ]; then
  echo "-y/--yes given, proceeding without asking." >&2
else
  read -r -p "Proceed? [y/N] " REPLY
  case "$REPLY" in
    [yY][eE][sS]|[yY]) ;;
    *)
      echo "Aborted. Nothing was changed." >&2
      exit 1
      ;;
  esac
fi

# ---------------------------------------------------------------------------
# flatten_into SOURCE_FOLDER_ID PREFIX — moves every file found anywhere
# under SOURCE_FOLDER_ID, recursively, directly into the backup folder,
# renamed "<PREFIX>_<original name>" for traceability. Folders themselves are
# left behind (now empty) for the later trash step to remove. A no-op if
# SOURCE_FOLDER_ID is empty/unset (e.g. this instance predates a folder).
# ---------------------------------------------------------------------------
flatten_into() {
  local source="$1" prefix="$2"
  [ -z "$source" ] && return
  local items
  items=$(gws drive files list \
    --params "$(jq -n --arg q "'${source}' in parents and trashed=false" '{q: $q, fields: "files(id,name,mimeType)"}')" \
    | jq -c '.files[]?')
  [ -z "$items" ] && return
  while IFS= read -r item; do
    [ -z "$item" ] && continue
    local id name mime
    id=$(echo "$item" | jq -r '.id')
    name=$(echo "$item" | jq -r '.name')
    mime=$(echo "$item" | jq -r '.mimeType')
    if [ "$mime" = "application/vnd.google-apps.folder" ]; then
      flatten_into "$id" "$prefix"
    else
      gws drive files update \
        --params "$(jq -n --arg id "$id" --arg add "$BACKUP_ID" --arg rm "$source" \
          '{fileId: $id, addParents: $add, removeParents: $rm}')" \
        --json "$(jq -n --arg name "${prefix}_${name}" '{name: $name}')" \
        >/dev/null
    fi
  done <<< "$items"
}

echo "Creating backup folder '${BACKUP_NAME}'..." >&2
BACKUP_ID=$(gws drive files create \
  --json "$(jq -n --arg name "${BACKUP_NAME}" '{name: $name, mimeType: "application/vnd.google-apps.folder", parents: []}')" \
  | jq -r '.id')
echo "  ${BACKUP_NAME}: ${BACKUP_ID}" >&2

echo "Preserving unfiled/unprocessed content..." >&2
flatten_into "${ARCHIVE_ID}" "ARCHIVE"
flatten_into "${INBOX_ID}" "INBOX"
flatten_into "${OUTBOX_ID}" "OUTBOX"
flatten_into "${PENDING_TRIAGE_ID}" "PENDING_TRIAGE"
flatten_into "${MIME_VALIDATED_ID}" "MIME_VALIDATED"
flatten_into "${PDF_FORMATTED_ID}" "PDF_FORMATTED"
flatten_into "${NO_TEXT_LAYER_ID}" "REVIEW-NO_TEXT_LAYER"
flatten_into "${CORRUPT_FILE_ID}" "REVIEW-CORRUPT_FILE"
flatten_into "${CLASSIFICATION_FAILED_ID}" "REVIEW-CLASSIFICATION_FAILED"
flatten_into "${PENDING_APPROVAL_ID}" "REVIEW-PENDING_APPROVAL"

if [ -n "$SCRIPT_ID" ]; then
  echo "Trashing Apps Script project..." >&2
  gws drive files update \
    --params "$(jq -n --arg id "$SCRIPT_ID" '{fileId: $id}')" \
    --json '{"trashed": true}' \
    >/dev/null
fi

echo "Trashing '${ROOT_NAME}' (includes CABINET/ and the now-emptied folder tree)..." >&2
gws drive files update \
  --params "$(jq -n --arg id "$ROOT_ID" '{fileId: $id}')" \
  --json '{"trashed": true}' \
  >/dev/null

if [ -d "${STATE_DIR}" ]; then
  rm -rf "${STATE_DIR}"
  echo "Removed local .deploy-state/${SLUG}/ (the instance's clasp binding/config are gone with it)" >&2
fi

cat >&2 <<EOF

Done.
  Preserved content: "${BACKUP_NAME}" at Drive root.
  Trashed: '${ROOT_NAME}' (CABINET/ + tree) and its Apps Script project —
  recoverable from Drive's Trash until it's emptied.
EOF
