# Isolated Dev Account — Runbook

The goal: a completely separate Google account for prototyping/development, fully isolated from the account that owns the real Filing Cabinet Drive/Apps Script instances — so nothing built or tested during development ever touches the account holding actual family documents. This is written now so the steps aren't lost, but **not executed yet** — see [CLAUDE.md](../CLAUDE.md)'s Sensitive Data Boundary and PLAN.md for why this stays documented-but-deferred rather than something `bin/deploy.sh` does today.

Everything below is each tool's own standard, documented usage — no custom scripts, no local credential-file management. `gcloud`, `gws`, and `clasp` are all designed to be logged into and out of directly; switching accounts is just running each tool's own login command again.

## Step 0 — Create the separate account

A Gmail "+alias" (`you+devtools@gmail.com`) does **not** work here — it's the same underlying account/session, no real isolation. You need a genuinely separate Google account: go to `accounts.google.com/signup` and create one normally. Nothing about this is scriptable.

**Do every browser-based step below (Cloud Console pages) in an Incognito/Private window, signed into *only* the dev account.** Confirmed directly, twice, that mixing accounts in one regular browser session causes real problems: an OAuth Client ID accidentally created under the wrong (personal) project, and a "you need additional access" error caused by Cloud Console's `authuser=N` URL parameter pointing at the wrong signed-in account slot. A single-account Incognito window sidesteps this whole class of mistake — no `authuser=` guessing needed.

## Step 1 — Create a GCP project under that new account

**Brand-new Google accounts must accept Cloud's Terms of Service once, in a browser, before `gcloud projects create` will work.** Confirmed directly: it fails with `ERROR: (gcloud.projects.create) Operation failed: 9: Callers must accept Terms of Service` otherwise — no CLI/API way to accept it. Fix: open `https://console.cloud.google.com/` logged in as the new account, click through the Terms of Service prompt (appears automatically on first visit), then proceed.

```
gcloud auth login --account=<devtools-account-email>
gcloud projects create <devtools-project-id> --account=<devtools-account-email>
gcloud services enable \
  script.googleapis.com \
  serviceusage.googleapis.com \
  drive.googleapis.com \
  logging.googleapis.com \
  --project=<devtools-project-id> --account=<devtools-account-email>
```
`gcloud auth login --account=` adds this account alongside any existing ones — standard, built-in multi-account support, nothing to undo or restore. Pick which is active any time with `gcloud config set account <email>`, or pass `--account=` per command.

## Step 2 — Log into `gws` as the dev account

```
gws auth setup --project=<devtools-project-id> --login
```
Confirmed via `gws`'s own docs: unlike `clasp`, it has no shared default OAuth client — every identity needs its own GCP project + client from the start, which is exactly what this walks through. Standard usage, nothing custom.

This walks through 5 steps interactively:
- **Step 4/5 (Workspace APIs):** select only **Google Drive** and **Apps Script** — matching exactly what this repo uses. Don't enable Sheets (explicitly ruled out, see CLAUDE.md), Gmail (not built yet, Milestone 4), or anything else offered.
- **Step 5/5 (OAuth credentials):** since there's no scriptable path to create an OAuth client, it walks you through two manual sub-steps in the Cloud Console and asks you to paste the resulting Client ID/Secret back in:
  - **Step A — OAuth consent screen** (a one-time, per-project prerequisite before any OAuth client can be created). The old `apis/credentials/consent` URL now redirects into Google's newer "Google Auth Platform" flow — confirmed directly, current path is `https://console.cloud.google.com/auth/overview?project=<devtools-project-id>` (click "Get started" if it lands on an intro page first). It's a 4-step wizard:
    1. **App Information** — app name (e.g. "Virtual Filing Cabinet (Dev)" — something that distinguishes it from a future production app name), User support email.
    2. **Audience** — confirmed directly: **External** is the only option available for a personal (non-Workspace) account — "Internal" isn't enabled.
    3. **Contact Information** — the dev account's own email.
    4. **Finish** — agree to terms, save.
    No scopes to configure here — `gws` requests scopes at login time, not in this wizard.
  - **Step B — Create the OAuth client**: from Step A's page, click **Clients** in the left-hand menu → Create Client → Application type: **Desktop app** → Redirect URI auto-negotiated (`http://localhost`), no manual entry needed.
  - **Step C — Add yourself as a test user (required, not optional):** the consent screen defaults to "Testing" publishing status, which blocks *everyone*, including the app's own owner account, from completing OAuth login until they're explicitly added as a test user — confirmed directly (`gws auth login` failed with "Error 403: access_denied ... has not completed the Google verification process" until this was done). On the Google Auth Platform page, find **Audience** → **Test users** → add `<devtools-account-email>` (the same account, since it's also the one doing the login) → retry the login.
  - **Double-check the browser is on the dev account and the `<devtools-project-id>` project before any of these sub-steps** — the Client ID's numeric prefix is the GCP project number, so it's a quick way to verify you got the right one afterward (e.g. it should match the project number from `gcloud projects describe <devtools-project-id>`, not your personal project's).

`gws` only holds one logged-in identity at a time. To switch back to your personal account later, just run its normal login again under that account: `gws auth setup --project=<personal-project-id> --login` (or `gws auth login` if it's already configured). No backup/restore step — logging in again is the standard way to switch.

## Step 3 — Log into `clasp` as the dev account

```
clasp login
```
Run with the dev account as the active Google session in your browser (or `clasp login --no-localhost` and follow the printed URL). `clasp`'s shared default OAuth client works fine for normal `create`/`push` under any identity — no custom client needed for this.

Same as `gws`: `clasp` only holds one logged-in identity at a time. Switch back to your personal account later with a plain `clasp login` again, under that account.

## Step 3.5 — Toggle on the Apps Script API for the dev account (separate from any GCP project setting)

**This is a per-account setting, distinct from the `script.googleapis.com` API already enabled on the GCP project in Step 1.** Confirmed directly: without it, the very first `clasp create` (which `bin/deploy.sh` does automatically when provisioning a new instance) fails with `User has not enabled the Apps Script API. Enable it by visiting https://script.google.com/home/usersettings then retry.` Visit that URL logged in as the dev account and toggle it on, then retry.

## Verifying who's logged in

**Never print/cat the full `~/.clasprc.json` or `~/.config/gws/credentials.*` to check this** — both contain live OAuth tokens (refresh/access/ID tokens), and dumping them exposes real credential material (confirmed the hard way: doing this once required revoking and re-issuing a token). Both tools have their own built-in, safe way to report the current identity — use these, not hand-parsing:
```bash
clasp show-authorized-user   # "You are logged in as <email>. OAuth client ID: ... (google-provided)."
gws auth status               # reports account/project/scopes as JSON
```

If a token/credential file ever does get exposed (printed somewhere it shouldn't have been — a chat log, a shared terminal, etc.), revoke it immediately: `curl -X POST https://oauth2.googleapis.com/revoke --data-urlencode "token=<the exposed token>"` (HTTP 200 with an empty body confirms success), then re-run the relevant tool's login command to get a fresh one.

## Step 4 — Prototype freely

With `gws`/`clasp` logged in as the dev account, `bin/deploy.sh "Some Test Name"` works exactly as it does today — the tooling never hardcodes an identity, it just inherits whatever's currently logged in. Everything created (Drive folders, the Apps Script project) lives entirely under the dev account, fully isolated from the real Filing Cabinet.

## `clasp run` automation (Script Properties + triggers) — IMPLEMENTED, blocked on an account lock, not yet fully verified

**Code changes made (uncommitted as of this writing):**
- `apps-script/src/appsscript.json`: `"executionApi": { "access": "MYSELF" }` (correct for this model — the dev account owns the scripts it calls `clasp run` against, not a separate identity) plus an **explicit `oauthScopes` array** — see the scopes finding below for why this is required, not optional.
- `apps-script/src/Config.gs`: added `setScriptProperties_(props)` (`PropertiesService.getScriptProperties().setProperties(props, true)`), the sole new function alongside `getFolderId_`.
- `bin/deploy.sh`: new "Phase 2.5" block after `clasp push` — finds or creates an API Executable deployment (see deployment finding below), then attempts `clasp run setScriptProperties_`/`clasp run installTriggers`, falling back to the original printed manual-instructions block for whichever step didn't succeed. Every command in this block is failure-tolerant (guarded against `set -euo pipefail` aborting the whole script) since neither prerequisite (custom-client login, per-instance GCP link) is guaranteed on any given run.

**Real bug found and fixed along the way (keep this regardless of whether clasp-run automation is ever finished):** `clasp create` clones the brand-new project's bare manifest down into `src/appsscript.json`, silently clobbering ours — confirmed directly, it stripped `enabledAdvancedServices` (needed by every `Drive.Files.copy` call in the pipeline) and `executionApi`. Since the very next step is `clasp push --force`, this would have permanently corrupted every brand-new instance's manifest, including a future real production deploy. Fixed in `bin/deploy.sh` by saving `src/appsscript.json`'s content to a shell variable immediately before `clasp create` and restoring it right after, before anything else touches the file.

**Deployment mechanics, confirmed directly:**
- `clasp create` auto-creates one default deployment with no `description` field — it's **read-only**; `clasp update-deployment` against it silently no-ops (prints "Read-only deployments may not be modified." but still exits 0, so a naive `if ! clasp update-deployment ...` check won't catch it). Never try to reuse this one.
- `clasp list-deployments --json`'s top-level shape is a plain array (not `{"deployments": [...]}`) — each entry has `deploymentId` and, once you've set one, `description`/`versionNumber`.
- The fix: match an existing deployment by `.description == "processInbox API executable"` (a marker only our own `create-deployment` calls set) and `update-deployment` *that* one; if none found, `create-deployment` fresh. This is what `bin/deploy.sh`'s Phase 2.5 now does.
- A deployment snapshots a specific version — after any manifest change (like adding `oauthScopes`), the existing deployment needs to be re-created/updated against the new push, not assumed still current.

**OAuth scopes, confirmed directly (this took several failed `clasp run` attempts to nail down):**
- `clasp run` requires the calling token to cover **all scopes the script itself uses**, not just clasp's own management scopes. Relying on Apps Script's automatic scope detection isn't enough for this — it's designed for normal trigger-based execution, not for a token requested ahead of time by an external caller.
- Get the authoritative list from the Apps Script editor: project dashboard (`https://script.google.com/home/projects/<scriptId>/overview`) → **Project OAuth Scopes**. For this pipeline: `https://www.googleapis.com/auth/drive`, `https://www.googleapis.com/auth/documents`, `https://www.googleapis.com/auth/script.scriptapp`. Declare these explicitly as `oauthScopes` in `appsscript.json` — don't rely on auto-detection for anything `clasp run` needs to work against.
- `clasp login --creds <file> --use-project-scopes` reads that `oauthScopes` array and requests *only* those — which drops clasp's own `script.deployments`/`script.projects`/etc., breaking `clasp create-deployment`/`list-deployments`/`push` for that same login. Add `--include-clasp-scopes` (only valid alongside `--use-project-scopes`) to get both sets in one token: `clasp login --creds client_secret.json --use-project-scopes --include-clasp-scopes`.

## Current blocker: the OAuth client keeps getting disabled

**This has happened twice now** — `gws auth status` (and by extension `clasp`, same client) reports `"token_error": "The OAuth client was disabled."`, `"token_valid": false`. First time, the user found and fixed it as what "appeared to be an automated account lock" from the Google side (not something either of us did) and it un-blocked cleanly. It recurred a second time mid-way through completing the `--include-clasp-scopes` consent flow. No pattern confirmed yet for what triggers it — worth expecting as a recurring friction point with a brand-new, unverified, Testing-mode OAuth app rather than a one-off fluke, until proven otherwise.

**Exact state to resume from, next session:**
- Test instance `Devtools Test 1` is fully deployed: Drive folder tree + Apps Script project exist (`scriptId: 1iVqcTn4eB3B0Z3rBFHAdjKamVRSoJYvQg6iVrAZ9gx0H-0kjzcXZjQZZ`), manifest pushed with `executionApi`+`oauthScopes`, one labeled deployment exists (`description: "processInbox API executable"`, `deploymentId: AKfycbxkmvScx4SQNFknWKjyMExQoaFYRyuqxwUZDw3nXiD4YqAONBzYSx74TNePAbKDbRgxLg` as of the last check — may need re-creating if the manifest changed again since).
- The one-time "Change project" GCP link **is done** for this instance (linked to `vfc-devtools-001` / `250314469267`).
- `clasp run installTriggers` had not yet succeeded before the lock hit — last attempt was mid-way through the `--include-clasp-scopes` consent flow (URL was issued, not completed).
- **Resume steps:** (1) check `gws auth status`/`clasp show-authorized-user` — if still showing `token_error`, the account/client needs unlocking again first (unclear yet whether this needs Google Support, waiting it out, or something the user can self-serve — not established); (2) once unlocked, re-run `clasp login --creds ~/.config/gws/client_secret.json --use-project-scopes --include-clasp-scopes` and complete the consent flow; (3) retry `clasp run installTriggers` and `clasp run setScriptProperties_`; (4) if those finally succeed manually, re-run `bin/deploy.sh -y "Devtools Test 1"` to confirm the *automated* path in Phase 2.5 works end-to-end, not just manual `clasp run` calls.

## Status

Steps 0-3.5 done and confirmed working. Step 4 (general prototyping) hasn't been separately exercised but is subsumed by the `clasp run` automation testing above (which did deploy `Devtools Test 1`). The `clasp run` automation itself is **implemented but not yet verified end-to-end** — blocked on the account lock described above. Nothing in `bin/deploy.sh`/`Config.gs`/`appsscript.json` has been committed yet.
