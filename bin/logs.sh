#!/usr/bin/env bash
# Pulls Apps Script execution logs for a deployed instance via `clasp logs`.
# Not part of the deploy/undeploy provisioning/teardown pair (see DESIGN.md
# "Single Deploy/Undeploy Process") — this is a third, distinct operational
# concern (observability), not a re-split of either.
#
# `clasp logs` needs the target Apps Script project bound to a *standard*
# GCP project (Apps Script's own auto-created default project isn't
# enough), with the Cloud Logging API enabled on it — confirmed via direct
# inspection of clasp's source: the "GCP project ID is not set, unable to
# continue" error comes from `.clasp.json` simply having no `projectId`
# field. That binding itself has no API (a one-time manual "Change project"
# click in the Apps Script editor's Project Settings, pasting a GCP project
# NUMBER) — this script can't automate that click, only the bookkeeping
# once you've done it and have the number in hand.
#
# Usage: bin/logs.sh <filing-cabinet-name> [--project-number N] [--watch] [--json]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APPS_SCRIPT_DIR="${REPO_ROOT}/apps-script"
# shellcheck source=bin/lib.sh
source "${SCRIPT_DIR}/lib.sh"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") <filing-cabinet-name> [--project-number N] [--watch] [--json]

Pulls Apps Script execution logs (console.log output, exceptions) for a
previously-deployed instance via 'clasp logs'.

One-time-per-instance manual step required before this can work at all:
  1. Open the Apps Script editor for the instance ('clasp open-script' from
     apps-script/, after this script has copied the right .clasp.json in —
     or find it at script.google.com).
  2. Project Settings -> Google Cloud Platform (GCP) Project -> Change
     project -> enter a standard GCP project's number (an existing one, or
     a minimal one you create yourself; either way, outside this script's
     scope to create).
  3. Enable the Cloud Logging API on that project if not already on:
       gcloud services enable logging.googleapis.com --project=<id>
  4. Note the project NUMBER shown on that same settings page (or in the
     Cloud Console) and pass it once via --project-number.

--project-number N   Bind this instance's logs to GCP project number N —
                      only needed once; persisted into
                      .deploy-state/<slug>/clasp.json for future runs.
--watch               Stream new log entries as they arrive (clasp logs --watch).
--json                Structured Cloud Logging entries instead of plain text.
EOF
}

ARGS=()
PROJECT_NUMBER=""
WATCH=false
JSON=false
while [ $# -gt 0 ]; do
  case "$1" in
    --project-number) PROJECT_NUMBER="${2:-}"; shift 2 ;;
    --watch) WATCH=true; shift ;;
    --json) JSON=true; shift ;;
    -h|--help) usage; exit 1 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done

if [ "${#ARGS[@]}" -ne 1 ]; then
  usage
  exit 1
fi
ROOT_NAME="${ARGS[0]}"

# Same per-instance .clasp.json resolution as deploy.sh/undeploy.sh — see
# DESIGN.md "Instances are self-contained" for why this indirection exists
# (clasp only ever looks at one .clasp.json in the current directory).
SLUG="$(slugify "${ROOT_NAME}")"
STATE_DIR="${REPO_ROOT}/.deploy-state/${SLUG}"
STATE_CLASP="${STATE_DIR}/clasp.json"

if [ ! -f "${STATE_CLASP}" ]; then
  echo "No deployed instance found for '${ROOT_NAME}' (expected ${STATE_CLASP})." >&2
  echo "Run bin/deploy.sh \"${ROOT_NAME}\" first." >&2
  exit 1
fi

EXISTING_PROJECT_ID="$(jq -r '.projectId // empty' "${STATE_CLASP}")"

if [ -z "${EXISTING_PROJECT_ID}" ] && [ -z "${PROJECT_NUMBER}" ]; then
  echo "'${ROOT_NAME}' isn't bound to a GCP project yet — clasp logs can't work until it is." >&2
  usage
  exit 1
fi

if [ -n "${PROJECT_NUMBER}" ]; then
  jq --arg pid "${PROJECT_NUMBER}" '.projectId = $pid' "${STATE_CLASP}" > "${STATE_CLASP}.tmp"
  mv "${STATE_CLASP}.tmp" "${STATE_CLASP}"
  echo "Bound '${ROOT_NAME}' to GCP project ${PROJECT_NUMBER} (saved for future runs)." >&2
fi

cd "${APPS_SCRIPT_DIR}"
cp "${STATE_CLASP}" .clasp.json

CLASP_ARGS=(logs)
[ "$WATCH" = true ] && CLASP_ARGS+=(--watch)
[ "$JSON" = true ] && CLASP_ARGS+=(--json)

if ! clasp "${CLASP_ARGS[@]}"; then
  echo "" >&2
  echo "clasp logs failed. Common causes:" >&2
  echo "  - The GCP project number is wrong, or the project no longer exists." >&2
  echo "  - Cloud Logging API isn't enabled on it:" >&2
  echo "      gcloud services enable logging.googleapis.com --project=<id>" >&2
  echo "  - The one-time 'Change project' link in the Apps Script editor was never done." >&2
  exit 1
fi
