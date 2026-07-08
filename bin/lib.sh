#!/usr/bin/env bash
# Shared helpers for bin/deploy.sh and bin/undeploy.sh. Not meant to be run
# directly — sourced by both, so the two scripts can't drift apart on shared
# logic (instance naming, auth, folder lookups). See DESIGN.md "Single
# Deploy/Undeploy Process".

# slugify STRING — filesystem/path-safe identifier for an instance name,
# e.g. "Virtual Filing Cabinet" -> "virtual-filing-cabinet".
slugify() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

# require_cmd NAME INSTALL_HINT — fail fast with a clear message rather than
# a raw command-not-found error.
require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required tool: $1 — $2" >&2
    exit 1
  fi
}

# gws() wrapper — the gws CLI's keyring backend prints a noisy "Using
# keyring backend: keyring" line to stderr on every single invocation;
# filter just that line so deploy/undeploy/test output stays readable.
# Stdout and the real exit code both pass through untouched — this only
# touches stderr.
gws() {
  command gws "$@" 2> >(grep -v '^Using keyring backend:' >&2)
}

# setup_gws_auth — opportunistic, not required. gws supports several auth
# backends of its own (gws auth login/setup, a credentials file, or a
# gcloud-minted token) and does not need gcloud at all if one of those is
# already configured. So: if a gcloud Application Default Credentials token
# is available, hand it to gws via GOOGLE_WORKSPACE_CLI_TOKEN (its
# highest-priority auth source); if not, leave it unset and let gws fall
# back to whatever it's already configured with. Never fatal here — if gws
# truly has no working credentials, its own commands will fail with a clear
# gws auth error (exit code 2). Do not make this a hard requirement again;
# doing so once already broke a working gws-keyring-only setup.
setup_gws_auth() {
  if GWS_TOKEN="$(gcloud auth application-default print-access-token 2>/dev/null)"; then
    export GOOGLE_WORKSPACE_CLI_TOKEN="$GWS_TOKEN"
  fi
}

# lookup_folder NAME PARENT_ID(optional) — prints the folder's ID if it
# already exists under PARENT_ID (or Drive root, if omitted), or nothing.
lookup_folder() {
  local name="$1" parent="${2:-}"
  local parent_clause
  if [ -n "$parent" ]; then
    parent_clause="'${parent}' in parents"
  else
    parent_clause="'root' in parents"
  fi
  local query="mimeType='application/vnd.google-apps.folder' and name='${name}' and trashed=false and ${parent_clause}"

  gws drive files list \
    --params "$(jq -n --arg q "$query" '{q: $q, fields: "files(id)"}')" \
    | jq -r '.files[0].id // empty'
}
