#!/usr/bin/env bash
# Single entry point that deploys the whole Virtual Filing Cabinet:
#   1. Drive folder skeleton (via gws)
#   2. The Apps Script project (via clasp) — provisioned if new, pushed either way
# Counterpart: bin/undeploy.sh. See DESIGN.md "Single Deploy/Undeploy Process"
# for why this stays one script instead of separate scripts per concern.
#
# Usage: bin/deploy.sh <filing-cabinet-name>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APPS_SCRIPT_DIR="${REPO_ROOT}/apps-script"
# shellcheck source=bin/lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [-y|--yes] <filing-cabinet-name>

Deploys (idempotently):
  1. The Drive folder structure:
       <name>/
         INBOX/
         OUTBOX/
         PROCESSING/
           PENDING_TRIAGE/
           MIME_VALIDATED/
           PDF_FORMATTED/
           REVIEW/
             NO_TEXT_LAYER/
             CORRUPT_FILE/
             CLASSIFICATION_FAILED/
             PENDING_APPROVAL/
         ARCHIVE/
           ORIGINAL/
           PDFS/
         CABINET/
     Plus a README.md inside INBOX/, OUTBOX/, PROCESSING/, and ARCHIVE/ —
     refreshed from config/drive-readmes/ every run — describing what holds
     true for files found in each.
  2. The apps-script/ Apps Script project (creates it on first run, pushes
     the current code every run).

Each <filing-cabinet-name> is a fully independent, self-contained instance —
its own Drive folder tree and its own Apps Script project (own triggers, own
Script Properties). Deploy as many instances as you want from this one
checkout; removing one (via bin/undeploy.sh) never affects any other. The
only thing NOT instance-scoped is whatever's hardcoded on the far side of a
third-party tool (e.g. where a scanner's cloud service itself deposits
files) — that's outside this script's control.

Pick a name that doesn't already exist in your Drive with unrelated content —
this script will happily nest the above structure inside an existing folder
of the same name if you let it.

-y/--yes skips the root-name-collision confirmation prompt (for scripted/CI
use — see bin/ci-test.sh). Only skip it if you're sure the name is unused or
you're deliberately reusing an existing instance.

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

# Each Filing Cabinet instance (distinguished by ROOT_NAME) must be fully
# self-contained: its own Drive folder tree and its own Apps Script project,
# so instances can be deployed, run, and removed independently of each other
# — none of this script's state is shared across instances. The Drive side
# is already instance-scoped (everything's looked up/created by ROOT_NAME
# below). The Apps Script side needs a per-instance clasp binding, since
# clasp itself only recognizes one `.clasp.json` at a time — see Phase 3.
SLUG="$(slugify "${ROOT_NAME}")"
STATE_DIR="${REPO_ROOT}/.deploy-state/${SLUG}"
STATE_CLASP="${STATE_DIR}/clasp.json"
STATE_CONFIG="${STATE_DIR}/config.yaml"

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
require_cmd gws "install: npm install -g @googleworkspace/cli (or brew install googleworkspace-cli)"
require_cmd gcloud "install: https://cloud.google.com/sdk/docs/install"
require_cmd jq "install via your package manager, e.g. brew install jq"
require_cmd clasp "install: npm install -g @google/clasp"

setup_gws_auth

# So relative paths to config/drive-readmes/*.md (used by upload_readme
# below) resolve correctly regardless of where this script was invoked from
# — gws's --upload only accepts paths within the current directory.
cd "${REPO_ROOT}"

# ---------------------------------------------------------------------------
# Phase 1: Drive folder structure via gws.
# ---------------------------------------------------------------------------

# create_folder NAME PARENT_ID(optional)
create_folder() {
  local name="$1" parent="${2:-}"
  local parents_json="[]"
  if [ -n "$parent" ]; then
    parents_json=$(jq -n --arg p "$parent" '[$p]')
  fi

  gws drive files create \
    --json "$(jq -n --arg name "$name" --argjson parents "$parents_json" \
      '{name: $name, mimeType: "application/vnd.google-apps.folder", parents: $parents}')" \
    | jq -r '.id'
}

# find_or_create NAME PARENT_ID(optional)
# Prints the folder's ID. Looks up by name+parent first; creates only if missing.
find_or_create() {
  local name="$1" parent="${2:-}"
  local existing_id
  existing_id=$(lookup_folder "$name" "$parent")
  if [ -n "$existing_id" ]; then
    echo "$existing_id"
    return
  fi
  create_folder "$name" "$parent"
}

# find_file_by_name NAME PARENT_ID — prints the ID of a (non-folder) file
# with this exact name directly under PARENT_ID, or nothing.
find_file_by_name() {
  local name="$1" parent="$2"
  gws drive files list \
    --params "$(jq -n --arg q "name='${name}' and '${parent}' in parents and trashed=false and mimeType!='application/vnd.google-apps.folder'" '{q: $q, fields: "files(id)"}')" \
    | jq -r '.files[0].id // empty'
}

# upload_readme FOLDER_ID TEMPLATE_PATH — finds or creates a README.md in
# FOLDER_ID and refreshes its content from TEMPLATE_PATH every run (the same
# idempotent-refresh pattern as config.yaml below), so the in-Drive
# documentation a human sees while browsing always matches what's committed
# rather than whatever was there when the folder was first created.
upload_readme() {
  local folder_id="$1" template_path="$2"
  local existing_id
  existing_id=$(find_file_by_name "README.md" "$folder_id")
  if [ -n "$existing_id" ]; then
    gws drive files update \
      --params "$(jq -n --arg id "$existing_id" '{fileId: $id}')" \
      --upload "$template_path" --upload-content-type "text/markdown" \
      >/dev/null
  else
    gws drive files create \
      --json "$(jq -n --arg name "README.md" --argjson parents "$(jq -n --arg p "$folder_id" '[$p]')" '{name: $name, parents: $parents}')" \
      --upload "$template_path" --upload-content-type "text/markdown" \
      >/dev/null
  fi
}

echo "Deploying '${ROOT_NAME}'..." >&2

# The root is the one place a name collision could nest this structure inside
# an unrelated existing folder with real data in it — confirm before reusing.
EXISTING_ROOT_ID=$(lookup_folder "${ROOT_NAME}")
if [ -n "$EXISTING_ROOT_ID" ]; then
  echo "A folder named '${ROOT_NAME}' already exists in Drive (id: ${EXISTING_ROOT_ID})." >&2
  if [ "$ASSUME_YES" = true ]; then
    echo "  -y/--yes given, reusing it without asking." >&2
  else
    read -r -p "Reuse it as the Filing Cabinet root and add INBOX/PROCESSING/ARCHIVE/CABINET into it? [y/N] " REPLY
    case "$REPLY" in
      [yY][eE][sS]|[yY]) ;;
      *)
        echo "Aborted. Re-run with a different name to avoid touching '${ROOT_NAME}'." >&2
        exit 1
        ;;
    esac
  fi
  ROOT_ID="$EXISTING_ROOT_ID"
else
  ROOT_ID=$(create_folder "${ROOT_NAME}")
fi
echo "  ${ROOT_NAME}: ${ROOT_ID}"

INBOX_ID=$(find_or_create "INBOX" "${ROOT_ID}")
echo "  INBOX: ${INBOX_ID}"
upload_readme "${INBOX_ID}" "config/drive-readmes/INBOX.md"

# OUTBOX is a top-level sibling of INBOX, not nested under PROCESSING/ — it's
# a terminal/happy-path destination, not an in-progress state. See DESIGN.md.
OUTBOX_ID=$(find_or_create "OUTBOX" "${ROOT_ID}")
echo "  OUTBOX: ${OUTBOX_ID}"
upload_readme "${OUTBOX_ID}" "config/drive-readmes/OUTBOX.md"

PROCESSING_ID=$(find_or_create "PROCESSING" "${ROOT_ID}")
echo "  PROCESSING: ${PROCESSING_ID}"
upload_readme "${PROCESSING_ID}" "config/drive-readmes/PROCESSING.md"

PENDING_TRIAGE_ID=$(find_or_create "PENDING_TRIAGE" "${PROCESSING_ID}")
echo "  PROCESSING/PENDING_TRIAGE: ${PENDING_TRIAGE_ID}"

MIME_VALIDATED_ID=$(find_or_create "MIME_VALIDATED" "${PROCESSING_ID}")
echo "  PROCESSING/MIME_VALIDATED: ${MIME_VALIDATED_ID}"

PDF_FORMATTED_ID=$(find_or_create "PDF_FORMATTED" "${PROCESSING_ID}")
echo "  PROCESSING/PDF_FORMATTED: ${PDF_FORMATTED_ID}"

REVIEW_ID=$(find_or_create "REVIEW" "${PROCESSING_ID}")
echo "  PROCESSING/REVIEW: ${REVIEW_ID}"

# Named individually (not a loop var) so each ID is available below for
# config.yaml — also keeps this bash-3.2-safe (no associative arrays), since
# that's still the default /bin/bash on macOS. SCREAMING_SNAKE_CASE, matching
# every other state/folder name in this pipeline.
NO_TEXT_LAYER_ID=$(find_or_create "NO_TEXT_LAYER" "${REVIEW_ID}")
echo "  PROCESSING/REVIEW/NO_TEXT_LAYER: ${NO_TEXT_LAYER_ID}"

CORRUPT_FILE_ID=$(find_or_create "CORRUPT_FILE" "${REVIEW_ID}")
echo "  PROCESSING/REVIEW/CORRUPT_FILE: ${CORRUPT_FILE_ID}"

CLASSIFICATION_FAILED_ID=$(find_or_create "CLASSIFICATION_FAILED" "${REVIEW_ID}")
echo "  PROCESSING/REVIEW/CLASSIFICATION_FAILED: ${CLASSIFICATION_FAILED_ID}"

PENDING_APPROVAL_ID=$(find_or_create "PENDING_APPROVAL" "${REVIEW_ID}")
echo "  PROCESSING/REVIEW/PENDING_APPROVAL: ${PENDING_APPROVAL_ID}"

ARCHIVE_ID=$(find_or_create "ARCHIVE" "${ROOT_ID}")
echo "  ARCHIVE: ${ARCHIVE_ID}"
upload_readme "${ARCHIVE_ID}" "config/drive-readmes/ARCHIVE.md"

ARCHIVE_ORIGINAL_ID=$(find_or_create "ORIGINAL" "${ARCHIVE_ID}")
echo "  ARCHIVE/ORIGINAL: ${ARCHIVE_ORIGINAL_ID}"

ARCHIVE_PDFS_ID=$(find_or_create "PDFS" "${ARCHIVE_ID}")
echo "  ARCHIVE/PDFS: ${ARCHIVE_PDFS_ID}"

CABINET_ID=$(find_or_create "CABINET" "${ROOT_ID}")
echo "  CABINET: ${CABINET_ID}"

# ---------------------------------------------------------------------------
# Phase 2: Apps Script project via clasp — create once, push every time.
# clasp has no fallback auth path, unlike gws, so its login check does fail
# fast (see lib.sh's setup_gws_auth comment for why gws's check doesn't).
#
# clasp only ever looks at one `.clasp.json` in the current directory, so to
# keep each instance's Apps Script binding separate, the real, durable
# scriptId mapping lives per-instance at .deploy-state/<slug>/clasp.json
# (gitignored). apps-script/.clasp.json is just a scratch "currently active"
# pointer that gets overwritten from that per-instance file at the start of
# every run — never assume it reflects whichever instance you last deployed.
# ---------------------------------------------------------------------------
if [ ! -f "${HOME}/.clasprc.json" ]; then
  echo "No clasp login found. Run this once, then re-run $(basename "$0"):" >&2
  echo "  clasp login" >&2
  exit 1
fi

mkdir -p "${STATE_DIR}"
cd "${APPS_SCRIPT_DIR}"

if [ -f "${STATE_CLASP}" ]; then
  cp "${STATE_CLASP}" .clasp.json
else
  rm -f .clasp.json
fi

if [ ! -f ".clasp.json" ]; then
  echo "No Apps Script project provisioned yet for '${ROOT_NAME}' — creating one..." >&2

  # clasp create clones the brand-new (bare) remote project's manifest down
  # into src/appsscript.json, clobbering our own committed one in the
  # process — confirmed directly (it silently stripped enabledAdvancedServices
  # and executionApi from a live run). Since the very next step is `clasp
  # push --force`, an unnoticed clobber here would get pushed right back up,
  # permanently corrupting every brand-new instance's manifest. Save our
  # version first, restore it right after — clasp push below is what's
  # actually supposed to make the remote match local, not clasp create.
  SAVED_APPSSCRIPT_JSON=$(cat src/appsscript.json)

  clasp create --type standalone --title "${ROOT_NAME}" --rootDir ./src
  echo "${SAVED_APPSSCRIPT_JSON}" > src/appsscript.json

  # A standalone Apps Script project IS a Drive file (scriptId == its Drive
  # file ID), and clasp create drops it wherever Google puts new root-level
  # files — not inside the folder tree above. Move it in for tidiness so it's
  # visible alongside INBOX/PROCESSING/ARCHIVE/CABINET rather than loose at
  # the top of My Drive (this also lets bin/undeploy.sh find it later by
  # searching inside the root folder, without needing local state). Only
  # done once, right after creation.
  NEW_SCRIPT_ID=$(jq -r '.scriptId' .clasp.json)
  CURRENT_PARENT=$(gws drive files get \
    --params "$(jq -n --arg id "$NEW_SCRIPT_ID" '{fileId: $id, fields: "parents"}')" \
    | jq -r '.parents[0] // empty')
  if [ -n "$CURRENT_PARENT" ] && [ "$CURRENT_PARENT" != "$ROOT_ID" ]; then
    gws drive files update \
      --params "$(jq -n --arg id "$NEW_SCRIPT_ID" --arg add "$ROOT_ID" --arg rm "$CURRENT_PARENT" \
        '{fileId: $id, addParents: $add, removeParents: $rm}')" \
      >/dev/null
    echo "  Moved Apps Script project into '${ROOT_NAME}'" >&2
  fi

  cp .clasp.json "${STATE_CLASP}"
fi

echo "Pushing apps-script/ ..." >&2
# --force: clasp otherwise prompts for confirmation whenever appsscript.json
# changed, and with no TTY attached (or when scripted) that prompt just
# silently no-ops ("Skipping push.") instead of pushing. deploy.sh's whole
# job is making the remote match local source, so always force it.
clasp push --force
SCRIPT_ID=$(jq -r '.scriptId' .clasp.json)

# ---------------------------------------------------------------------------
# Phase 2.5: attempt clasp-run automation (Script Properties + trigger
# install) — see docs/gcp-automation-bootstrap.md. Requires: (a) clasp
# logged in with a custom OAuth client capable of `clasp run` (the shared
# default client can't do this), and (b) this instance's Apps Script project
# already linked to a standard GCP project via the editor's "Change project"
# (no API for that link — confirmed, genuinely irreducible, has to happen
# once per instance by hand). Neither is guaranteed on any given run, so
# every command here is failure-tolerant: if this whole section fails,
# deploy.sh falls back to printing the manual instructions at the end,
# exactly as it always has. deploy.sh is idempotent, so an instance that
# fails here today (e.g. brand new, not yet linked) can simply be
# re-deployed later once those prerequisites exist.
# ---------------------------------------------------------------------------
DEPLOYMENT_DESCRIPTION="processInbox API executable"
AUTOMATION_OK=true

# clasp create already auto-creates one default (unlabeled — no description
# field at all) deployment for every brand-new project — confirmed directly.
# So: reuse whatever deployment already exists (there's normally exactly
# one), rather than matching by description and potentially creating a
# second, redundant one alongside that default. --json's top-level shape is
# a plain array (confirmed directly, not an object with a "deployments"
# key), so this is deliberately tolerant of that.
EXISTING_DEPLOYMENT_ID=""
if DEPLOYMENTS_JSON=$(clasp list-deployments --json 2>/dev/null); then
  EXISTING_DEPLOYMENT_ID=$(echo "${DEPLOYMENTS_JSON}" \
    | jq -r 'if type == "array" then . else (.deployments // []) end
             | .[]? | (.deploymentId // .id) // empty' 2>/dev/null \
    | head -1) || EXISTING_DEPLOYMENT_ID=""
fi

if [ -n "${EXISTING_DEPLOYMENT_ID}" ]; then
  if ! clasp update-deployment "${EXISTING_DEPLOYMENT_ID}" --description "${DEPLOYMENT_DESCRIPTION}" >&2; then
    echo "  Warning: failed to update existing API Executable deployment (${EXISTING_DEPLOYMENT_ID})." >&2
    AUTOMATION_OK=false
  fi
else
  if ! clasp create-deployment --description "${DEPLOYMENT_DESCRIPTION}" >&2; then
    echo "  No API Executable deployment yet (create-deployment failed) — clasp run automation unavailable this run." >&2
    AUTOMATION_OK=false
  fi
fi

SCRIPT_PROPS_SET=false
TRIGGER_INSTALLED=false
if [ "${AUTOMATION_OK}" = true ]; then
  PROPS_JSON=$(jq -n \
    --arg inbox "${INBOX_ID}" --arg outbox "${OUTBOX_ID}" \
    --arg pending_triage "${PENDING_TRIAGE_ID}" --arg mime_validated "${MIME_VALIDATED_ID}" \
    --arg pdf_formatted "${PDF_FORMATTED_ID}" --arg no_text_layer "${NO_TEXT_LAYER_ID}" \
    --arg corrupt_file "${CORRUPT_FILE_ID}" --arg archive_original "${ARCHIVE_ORIGINAL_ID}" \
    --arg archive_pdfs "${ARCHIVE_PDFS_ID}" \
    '{
      INBOX_FOLDER_ID: $inbox,
      OUTBOX_FOLDER_ID: $outbox,
      PROCESSING_PENDING_TRIAGE_FOLDER_ID: $pending_triage,
      PROCESSING_MIME_VALIDATED_FOLDER_ID: $mime_validated,
      PROCESSING_PDF_FORMATTED_FOLDER_ID: $pdf_formatted,
      REVIEW_NO_TEXT_LAYER_FOLDER_ID: $no_text_layer,
      REVIEW_CORRUPT_FILE_FOLDER_ID: $corrupt_file,
      ARCHIVE_ORIGINAL_FOLDER_ID: $archive_original,
      ARCHIVE_PDFS_FOLDER_ID: $archive_pdfs
    }')

  if clasp run setScriptProperties_ --params "[${PROPS_JSON}]" >&2; then
    SCRIPT_PROPS_SET=true
  else
    echo "  clasp run setScriptProperties_ failed — likely not yet linked to a GCP project (see docs/gcp-automation-bootstrap.md)." >&2
  fi

  if clasp run installTriggers >&2; then
    TRIGGER_INSTALLED=true
  else
    echo "  clasp run installTriggers failed — likely not yet linked to a GCP project (see docs/gcp-automation-bootstrap.md)." >&2
  fi
fi

cd "${REPO_ROOT}"

# ---------------------------------------------------------------------------
# Phase 3: write the per-instance config file. All these values are already
# known/reported above — persist them as structured YAML (not just terminal
# output) so other tooling/scripts can consume them without scraping logs.
# Gitignored (.deploy-state/), never committed, and not itself a secret store
# — see docs/setup-checklist.md for why Script Properties stay a manual copy
# despite these values being written here too.
# ---------------------------------------------------------------------------
cat > "${STATE_CONFIG}" <<EOF
# Generated by bin/deploy.sh for '${ROOT_NAME}' — do not hand-edit.
# Re-run bin/deploy.sh to refresh; values are stable once created.
instance_name: "${ROOT_NAME}"
root_folder_id: "${ROOT_ID}"
apps_script:
  script_id: "${SCRIPT_ID}"
folders:
  inbox: "${INBOX_ID}"
  outbox: "${OUTBOX_ID}"
  processing: "${PROCESSING_ID}"
  processing_pending_triage: "${PENDING_TRIAGE_ID}"
  processing_mime_validated: "${MIME_VALIDATED_ID}"
  processing_pdf_formatted: "${PDF_FORMATTED_ID}"
  processing_review: "${REVIEW_ID}"
  processing_review_no_text_layer: "${NO_TEXT_LAYER_ID}"
  processing_review_corrupt_file: "${CORRUPT_FILE_ID}"
  processing_review_classification_failed: "${CLASSIFICATION_FAILED_ID}"
  processing_review_pending_approval: "${PENDING_APPROVAL_ID}"
  archive: "${ARCHIVE_ID}"
  archive_original: "${ARCHIVE_ORIGINAL_ID}"
  archive_pdfs: "${ARCHIVE_PDFS_ID}"
  cabinet: "${CABINET_ID}"
EOF
echo "  Wrote ${STATE_CONFIG#"${REPO_ROOT}"/}" >&2

# ---------------------------------------------------------------------------
# What's left, if anything: Script Properties/trigger install are now
# attempted automatically above via `clasp run` (see docs/gcp-automation-
# bootstrap.md) — this only prints manual fallback instructions for whatever
# didn't succeed (e.g. a brand-new instance not yet linked to a GCP project,
# or clasp not logged in with a custom-client credential capable of `clasp
# run`). Re-running deploy.sh after fixing either prerequisite completes the
# rest with no further action.
# ---------------------------------------------------------------------------
if [ "${SCRIPT_PROPS_SET}" = true ] && [ "${TRIGGER_INSTALLED}" = true ]; then
  echo "" >&2
  echo "Done. Script Properties set and trigger installed automatically — no manual steps remain." >&2
else
  cat >&2 <<EOF

Done. Some manual step(s) remain — open the Apps Script editor (run
'clasp open-script' from apps-script/, or find the project at script.google.com):
EOF
  if [ "${SCRIPT_PROPS_SET}" = false ]; then
    cat >&2 <<EOF

1. Project Settings -> Script Properties -> add:
     INBOX_FOLDER_ID                  = ${INBOX_ID}
     OUTBOX_FOLDER_ID                 = ${OUTBOX_ID}
     PROCESSING_PENDING_TRIAGE_FOLDER_ID = ${PENDING_TRIAGE_ID}
     PROCESSING_MIME_VALIDATED_FOLDER_ID = ${MIME_VALIDATED_ID}
     PROCESSING_PDF_FORMATTED_FOLDER_ID = ${PDF_FORMATTED_ID}
     REVIEW_NO_TEXT_LAYER_FOLDER_ID    = ${NO_TEXT_LAYER_ID}
     REVIEW_CORRUPT_FILE_FOLDER_ID     = ${CORRUPT_FILE_ID}
     ARCHIVE_ORIGINAL_FOLDER_ID        = ${ARCHIVE_ORIGINAL_ID}
     ARCHIVE_PDFS_FOLDER_ID            = ${ARCHIVE_PDFS_ID}
   (also available any time in ${STATE_CONFIG#"${REPO_ROOT}"/})
EOF
  fi
  if [ "${TRIGGER_INSTALLED}" = false ]; then
    cat >&2 <<EOF

2. Run installTriggers() once from the editor (requires interactive
   authorization the first time). Registers the single processInbox trigger
   — future pipeline steps are added as chained function calls inside
   processInbox's own logic, not as additional triggers, so this stays a
   one-time step even as the pipeline grows.
EOF
  fi
  cat >&2 <<EOF

If this is a brand-new instance, this is likely because it isn't yet linked
to a GCP project for clasp run (see docs/gcp-automation-bootstrap.md) — do
that link once, then just re-run deploy.sh to finish automatically.
EOF
fi
