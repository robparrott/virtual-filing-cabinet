# GCP Automation Bootstrap (deferred — not yet done)

This documents the one-time setup needed to fully automate the two things `bin/logs.sh` (see [deploy-runbook.md](deploy-runbook.md)) does *not* cover: Script Properties and trigger installation. It's written now so the steps aren't lost, but **deliberately not executed yet** — see [CLAUDE.md](../CLAUDE.md)'s Sensitive Data Boundary and PLAN.md for why this stays a documented-but-deferred step rather than something `bin/deploy.sh` does automatically today.

## Why this is bigger than `bin/logs.sh`'s bootstrap

`clasp logs` only needs the target Apps Script project bound to a standard GCP project with Cloud Logging enabled (see `bin/logs.sh`'s own usage text). Automating Script Properties and triggers needs more: both go through `clasp run <function>`, which calls a script-side function remotely via the Apps Script API — and `clasp`'s own shared default OAuth client is documented as not working for `clasp run`. That means **bringing your own OAuth client**, which is a real, separate piece of infrastructure, not a one-line config change.

The plan is to do this under **a separate Google account kept for dev purposes**, not the account that owns the real Filing Cabinet Drive/Apps Script instances — isolating the OAuth grant/GCP project used for this tooling from the account holding actual family documents.

## Steps (to be done later, under the alternate dev account)

1. **Create (or designate) a GCP project** under the alternate account:
   ```
   gcloud projects create <project-id>
   ```

2. **Enable the required APIs** on it:
   ```
   gcloud services enable \
     script.googleapis.com \
     serviceusage.googleapis.com \
     drive.googleapis.com \
     logging.googleapis.com \
     --project=<project-id>
   ```

3. **Create an OAuth 2.0 Desktop app client** in that project — Cloud Console UI (APIs & Services → Credentials → Create Credentials → OAuth client ID → Desktop app). No scriptable path found for this on a personal-style account (confirmed via research, not assumed). Download the resulting `client_secret.json`.

4. **Log in with it:**
   ```
   clasp login --creds client_secret.json --use-project-scopes
   ```

5. **Toggle on the Apps Script API** for the account being used, at `script.google.com/home/usersettings`.

6. **Open practical wrinkle to resolve at bootstrap time, not here:** `clasp` stores exactly one global `~/.clasprc.json`. Logging in with the alt account's own credentials (step 4) means that identity is what's active for *every* clasp command afterward — including the normal `clasp create`/`clasp push` calls `bin/deploy.sh` already makes today under the real account. Decide then whether that's fine (e.g. the alt account is also given edit access to the real instances' Apps Script projects) or whether some toggle-between-logins workflow is needed. Not designed here since this whole step is deferred.

7. **Manifest change** (small, not sensitive, can be done independent of the account work above): add to `apps-script/src/appsscript.json`:
   ```json
   "executionApi": { "access": "MYSELF" }
   ```
   and add to `apps-script/src/Config.gs` (the sole `PropertiesService` access point):
   ```js
   function setScriptProperties_(props) {
     PropertiesService.getScriptProperties().setProperties(props, true);
   }
   ```

8. **Per-instance, once this is all in place:** `clasp run setScriptProperties_ --params '[{"INBOX_FOLDER_ID": "...", ...}]'` and `clasp run installTriggers` become callable from `bin/deploy.sh`, replacing the two manual steps in [setup-checklist.md](setup-checklist.md). Each Apps Script project still needs the one-time "Change project" GCP-project link described in `bin/logs.sh`'s usage text before `clasp run` works for it — same constraint as logs, no way around it (confirmed: no API for that specific link).

## Not done yet

Nothing above has been executed. `bin/deploy.sh`, `Config.gs`, `Triggers.gs`, and `appsscript.json` are unchanged by this document — Script Properties and trigger installation remain exactly as manual as described in [setup-checklist.md](setup-checklist.md) until this bootstrap actually happens.
