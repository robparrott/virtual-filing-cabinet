#!/usr/bin/env bash
# Orchestrates the full ephemeral-instance test cycle: deploy -> test ->
# undeploy -> report. The shape a CI/CD job would run — see DESIGN.md
# "Single Deploy/Undeploy Process" and docs/testing-plan.md.
#
#   bin/ci-test.sh [-y|--yes] [instance-name] [scenario]
#
# If instance-name is omitted, a fresh one is generated
# (TEST_FILING_CABINET_<epoch seconds>) so repeated/parallel runs never
# collide. -y/--yes is passed through to deploy.sh/undeploy.sh to skip their
# interactive confirmations (required for unattended use — without it, a
# confirmation prompt would hang forever with no terminal attached).
#
# undeploy always runs, even if the test step fails, via a trap — so a
# failed run never leaves an orphaned instance behind.
#
# NOT wired into any actual CI/CD system yet (see PLAN.md Milestone 6) —
# this script is the shape that would be, once dropped into one. One real
# limitation blocks fully unattended use today: test/run-tests.sh's scenarios
# need their Script Properties and installTriggers() done by hand in the
# Apps Script editor (see docs/setup-checklist.md) for whatever instance
# name gets used. Fuller automation of both (via clasp run) is planned but
# deliberately deferred — see docs/gcp-automation-bootstrap.md — and even
# once built, this script stays fully ephemeral by design (a brand-new
# instance would still need that bootstrap's one-time per-instance GCP
# project link, so making instances long-lived here wouldn't help). Until
# then, expect this to time out on a fresh auto-generated instance unless
# you complete those two steps for it within the wait window.

set -uo pipefail  # not -e: we need to run undeploy even if the test step fails

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [-y|--yes] [instance-name] [scenario]

Runs: bin/deploy.sh -> test/run-tests.sh -> bin/undeploy.sh, always tearing
down (even on failure), and prints the test result.

  instance-name   defaults to TEST_FILING_CABINET_<epoch seconds>
  scenario        passed through to test/run-tests.sh (default: all)
  -y/--yes        skip deploy/undeploy confirmation prompts (needed for any
                  unattended/CI use)

Examples:
  $(basename "$0") -y
  $(basename "$0") -y "TEST_FILING_CABINET_1234" ingest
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

NAME="${ARGS[0]:-TEST_FILING_CABINET_$(date +%s)}"
SCENARIO="${ARGS[1]:-all}"
YES_FLAG=()
[ "$ASSUME_YES" = true ] && YES_FLAG=(-y)

echo "=== ci-test: ${NAME} (${SCENARIO}) ===" >&2

cleanup() {
  echo "=== tearing down ${NAME} ===" >&2
  "${REPO_ROOT}/bin/undeploy.sh" "${YES_FLAG[@]}" "${NAME}" >&2
}
trap cleanup EXIT

echo "=== deploying ${NAME} ===" >&2
if ! "${REPO_ROOT}/bin/deploy.sh" "${YES_FLAG[@]}" "${NAME}" >&2; then
  echo "FAIL (deploy step failed)"
  exit 1
fi

echo "=== testing ${NAME} ===" >&2
RESULT="$("${REPO_ROOT}/test/run-tests.sh" "${NAME}" "${SCENARIO}")"
TEST_EXIT=$?

echo "${RESULT}"
exit "${TEST_EXIT}"
