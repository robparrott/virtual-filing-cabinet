# Deploy Runbook (manual — no CI)

`bin/deploy.sh` is the single entry point that deploys everything: the Drive folder structure and the Apps Script project. One command, run again any time to pick up folder or code changes. `bin/undeploy.sh` is its counterpart — tears an instance down while preserving anything not yet processed. See [DESIGN.md](../DESIGN.md) "Single Deploy/Undeploy Process" for why these stay two scripts (sharing `bin/lib.sh`) instead of several per-concern scripts.

## Prerequisites

- [`gws`](https://github.com/googleworkspace/cli) — `npm install -g @googleworkspace/cli`, `brew install googleworkspace-cli`, or a binary from its [releases page](https://github.com/googleworkspace/cli/releases).
- [`gcloud`](https://cloud.google.com/sdk/docs/install) — only used opportunistically, see below. `bin/deploy.sh` still requires the binary to be *installed* (it's in the preflight check), but not necessarily logged in.
- `jq`.
- [`clasp`](https://github.com/google/clasp) — `npm install -g @google/clasp`.

`bin/deploy.sh` checks for all four at startup and tells you exactly what's missing rather than failing with a raw command-not-found error.

**`bin/deploy.sh` never logs you in itself.** It's automation, not a credential manager — it inherits whatever credentials you already have in place. There are two independent auth stories here:

- **`gws`/Drive** — `gws` supports several auth backends on its own (`gws auth login`/`gws auth setup`, a credentials file, or an externally-supplied token) and doesn't need `gcloud` at all if you've already set one of those up. `bin/deploy.sh` *opportunistically* checks for a `gcloud` Application Default Credentials token and hands it to `gws` if one exists; if not, it just leaves `gws` to use whatever it's already configured with. Pick **one** setup, once:
  ```
  gcloud auth application-default login --scopes=openid,https://www.googleapis.com/auth/drive,https://www.googleapis.com/auth/userinfo.email
  ```
  or
  ```
  gws auth setup   # or: gws auth login
  ```
- **`clasp`** — this one *is* required; `clasp` has no fallback auth path, so `bin/deploy.sh` checks for it and fails fast with the exact command if it's missing:
  ```
  clasp login
  ```

After the one-time login(s), every future run of `bin/deploy.sh` just reuses whatever's cached silently — no browser, no re-login.

## Run

```
./bin/deploy.sh "Virtual Filing Cabinet"
```
Running it with no argument (or `-h`/`--help`) prints usage and exits — it never guesses a default name. Pick a name that doesn't collide with anything you already have in Drive (see the root name collision guard below). Add `-y`/`--yes` to skip that collision confirmation for scripted/unattended use (see `bin/ci-test.sh` below) — leave it off for normal interactive use.

**What it does, in order:**

1. **Opportunistic `gcloud` token for `gws`/Drive:** tries `gcloud auth application-default print-access-token`. If that succeeds, the token is passed to `gws` via `GOOGLE_WORKSPACE_CLI_TOKEN`. If it fails (no `gcloud` login, or no `gcloud` at all beyond the binary), `bin/deploy.sh` does **not** treat that as an error — it just proceeds without setting the env var, so `gws` falls back to its own configured auth (e.g. `gws auth login`'s keyring-stored credentials). Only if `gws` genuinely has no working auth at all will the Drive calls in step 2 fail, with `gws`'s own auth error (exit code `2`).
2. **Drive folder structure:** for each folder in the target tree (`INBOX`, `OUTBOX` — top-level, sibling of `INBOX` — `PROCESSING`, `PROCESSING/PENDING_TRIAGE`, `PROCESSING/MIME_VALIDATED`, `PROCESSING/PDF_FORMATTED`, `PROCESSING/REVIEW` and its four issue-class children (`NO_TEXT_LAYER`, `CORRUPT_FILE`, `CLASSIFICATION_FAILED`, `PENDING_APPROVAL`), `ARCHIVE` (with `ORIGINAL`/`PDFS`), `CABINET`), it looks up whether a folder with that name already exists under the right parent and reuses it, or creates it if not. Safe to re-run — running it twice produces the same tree, not duplicates. It also uploads/refreshes a `README.md` into `INBOX/`, `OUTBOX/`, `PROCESSING/`, and `ARCHIVE/` from `config/drive-readmes/*.md` — same idempotent-refresh pattern as `config.yaml` below.
3. **Root name collision guard:** if a folder named `<name>` already exists at your Drive root — e.g. you already have an unrelated folder with real data under that exact name — the script stops and asks for confirmation before nesting the structure into it. Answering no (or piping non-interactive input) aborts safely.
4. **Apps Script auth check (`clasp`):** checks for `~/.clasprc.json`. If it's missing, it prints the exact login command (`clasp login`) and exits — same rule as step 1, no login triggered automatically.
5. **Load this instance's Apps Script binding:** if `.deploy-state/<slug>/clasp.json` exists for this `<name>` (`<slug>` is the name, lowercased and hyphenated), it's copied into `apps-script/.clasp.json`; otherwise any stale `.clasp.json` from a *different* instance is removed so it can't leak in. If still missing after that, it runs `clasp create --type standalone --title "<name>" --rootDir ./src` to provision a brand-new Apps Script project, then saves the result back to `.deploy-state/<slug>/clasp.json` for next time. See "Multiple instances" below.
6. **Move the script into the Filing Cabinet (new projects only):** a standalone Apps Script project is itself a Drive file (its `scriptId` **is** its Drive file ID), and `clasp create` drops it wherever Google puts new root-level files — not inside the folder tree from step 2. Right after creation, `deploy.sh` reparents that file into the Filing Cabinet root (`gws drive files update` with `addParents`/`removeParents`) so it's visible alongside `INBOX/`, `PROCESSING/`, `ARCHIVE/`, `CABINET/` instead of sitting loose at the top of My Drive — this also lets `bin/undeploy.sh` find it later purely by looking inside the root folder, with no local state required. This only runs once, immediately after `clasp create` — if you manually move the script elsewhere later, `deploy.sh` won't fight you on subsequent runs.
7. **Push the code:** `clasp push` from `apps-script/` — runs every time, whether the project was just created or already existed. Since `processInbox` runs via a time-driven trigger rather than a Web App, Apps Script always executes against the latest pushed content; there's no separate `clasp deploy` versioning step.
8. **Write `.deploy-state/<slug>/config.yaml`:** every folder ID and the Apps Script `scriptId` — everything just reported to the terminal above — persisted as structured YAML for other tooling/scripts to read, not just terminal scrollback. Regenerated (overwritten) on every run.

## Multiple instances

Each `<filing-cabinet-name>` is a fully self-contained instance — its own Drive folder tree and its own Apps Script project, with no shared state between instances. Deploy as many as you want from the same checkout:
```
./bin/deploy.sh "Family Filing Cabinet"
./bin/deploy.sh "Test Filing Cabinet"
```
Each gets its own `.deploy-state/<slug>/clasp.json` (gitignored), so re-running `./bin/deploy.sh "Family Filing Cabinet"` later still targets the right Apps Script project even after you've deployed other instances in between. `clasp` itself only ever recognizes one `.clasp.json` at a time, so `apps-script/.clasp.json` is just a scratch file `deploy.sh` overwrites from the right instance's stored binding at the start of every run — don't treat it as meaningful outside of that run.

Removing an instance (delete its Drive folders and its Apps Script project — see Rollback below, and also delete its `.deploy-state/<slug>/` directory) has no effect on any other instance.

The one thing that isn't instance-scoped: anything hardcoded on the far side of a third-party tool, like where a scanner's cloud service deposits files. That has to be manually pointed at the correct instance's `INBOX/` per `docs/setup-checklist.md` — it's outside what `deploy.sh` can control.

## Two steps deploy.sh deliberately does NOT automate

1. **Setting Script Properties** (`INBOX_FOLDER_ID`, `OUTBOX_FOLDER_ID`, `PROCESSING_PENDING_TRIAGE_FOLDER_ID`, `PROCESSING_MIME_VALIDATED_FOLDER_ID`, `PROCESSING_PDF_FORMATTED_FOLDER_ID`, `REVIEW_NO_TEXT_LAYER_FOLDER_ID`, `REVIEW_CORRUPT_FILE_FOLDER_ID`, `ARCHIVE_ORIGINAL_FOLDER_ID`, `ARCHIVE_PDFS_FOLDER_ID`) — the script prints the exact values at the end (and writes them to `.deploy-state/<slug>/config.yaml`, see below), but you paste them into the Apps Script editor's Project Settings → Script Properties yourself. This is intentional, not a gap: our own Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md) says these values are never set via `clasp`/CLI automation, only by hand in the editor.
2. **Running `installTriggers()` once** — Apps Script requires a human to interactively authorize a script the first time it creates triggers; there's no way to script around that. Registers the single `processInbox` trigger — future pipeline steps chain inside `processInbox`'s own logic, not as additional triggers, so this stays a one-time step even as the pipeline grows.

`bin/deploy.sh`'s final output tells you exactly what to paste and do for both.

Fully automating both is possible but requires bringing your own OAuth client for `clasp run` (clasp's shared default client doesn't work for it) — see [docs/gcp-automation-bootstrap.md](gcp-automation-bootstrap.md) for the deferred plan; not done yet.

## Pulling execution logs: `bin/logs.sh`

`bin/deploy.sh` doesn't set this up automatically, but `bin/logs.sh <name>` gets `clasp logs` working with a smaller one-time cost than the full bootstrap above — no new OAuth client needed, just binding the instance's Apps Script project to *some* standard GCP project (with Cloud Logging enabled):

```
./bin/logs.sh "Virtual Filing Cabinet"                          # after already bound once
./bin/logs.sh "Virtual Filing Cabinet" --project-number 123456789012  # first time, or to rebind
./bin/logs.sh "Virtual Filing Cabinet" --watch                  # stream new entries
```

The one-time manual step (`bin/logs.sh`'s own usage text spells this out): open the Apps Script editor for the instance, Project Settings → Google Cloud Platform (GCP) Project → Change project → paste a standard GCP project's number. There's no API for this specific link — confirmed via direct inspection of `clasp`'s source, which itself just opens a browser and prompts a human for the same number. Once done, `--project-number` only needs to be passed once; it's persisted into `.deploy-state/<slug>/clasp.json` for future runs.

## The per-instance config file

`.deploy-state/<slug>/config.yaml` (gitignored) is written/refreshed on every `deploy.sh` run:
```yaml
instance_name: "Virtual Filing Cabinet"
root_folder_id: "1AbC..."
apps_script:
  script_id: "1AbC..."
folders:
  inbox: "1AbC..."
  outbox: "1AbC..."
  processing: "1AbC..."
  processing_pending_triage: "1AbC..."
  processing_mime_validated: "1AbC..."
  processing_pdf_formatted: "1AbC..."
  processing_review: "1AbC..."
  processing_review_no_text_layer: "1AbC..."
  processing_review_corrupt_file: "1AbC..."
  processing_review_classification_failed: "1AbC..."
  processing_review_pending_approval: "1AbC..."
  archive: "1AbC..."
  archive_original: "1AbC..."
  archive_pdfs: "1AbC..."
  cabinet: "1AbC..."
```
It's meant for other tooling/scripts to read (plain YAML, no bespoke format) — not something `bin/undeploy.sh` depends on; that script always re-resolves everything live against Drive (see its own section below), so it works even without this file existing locally.

## What deploy.sh does NOT do

Committing/pushing this repo to git is a separate, manual step (`git add`/`commit`/`push`) — deploying the Drive+Apps Script infrastructure and managing this repo's source history are different concerns, kept deliberately separate.

## Troubleshooting

- **`gws` auth errors (exit code `2`):** depends on which auth path you're using —
  - If you're using `gcloud`: the cached Application Default Credentials may have been revoked. Re-run `gcloud auth application-default login --scopes=openid,https://www.googleapis.com/auth/drive,https://www.googleapis.com/auth/userinfo.email` directly, then re-run `bin/deploy.sh`.
  - If you're using `gws`'s own login: re-run `gws auth setup` or `gws auth login`.
- **Verify `gws`/Drive auth independently of `deploy.sh`:**
  ```
  gws drive files list --params '{"pageSize": 1}'
  ```
  JSON back (even an empty file list) means auth is fine — `gws` will use whatever auth source it's configured with (no need to manually export `GOOGLE_WORKSPACE_CLI_TOKEN` unless you're specifically testing the `gcloud` token path).
- **`clasp` errors about login/permissions:** re-run `clasp login` directly, then re-run `bin/deploy.sh`.
- **No `gcloud` at all?** `bin/deploy.sh`'s preflight check still requires the `gcloud` binary to be installed (even if you never log in with it) since it's used opportunistically — install it, then rely on `gws auth setup`/`gws auth login` for actual auth instead of `gcloud auth application-default login`.

## Rollback

- **Drive folders:** the script only creates folders, never deletes or modifies. If something was created by mistake, remove it manually in Drive.
- **Apps Script code:** `git checkout <previous-commit>` then `cd apps-script && clasp push` again.
- **Removing an instance entirely:** use `bin/undeploy.sh` — see below.

## Undeploy

`bin/undeploy.sh "<name>"` tears an instance down. Same required-argument shape as `deploy.sh` (including `-y`/`--yes` to skip its confirmation for scripted/unattended use); no-argument (or `-h`/`--help`) prints usage. Preflight requires `gws`, `gcloud`, `jq` (not `clasp` — removal doesn't need it, see below).

**Data safety is the whole point of this script, not an afterthought:**
- `ARCHIVE/`, `INBOX/`, `OUTBOX/`, and everything under `PROCESSING/` (`PENDING_TRIAGE/`, `MIME_VALIDATED/`, `PDF_FORMATTED/`, plus all four `REVIEW/*` folders) are **preserved** — nothing there is safe to discard: `ARCHIVE/` is the permanent source of truth, and the rest hasn't finished being processed or resolved yet.
- Only `CABINET/` is discarded — it's explicitly a disposable, regenerable derivative of `ARCHIVE/` (see DESIGN.md Principles), i.e. "the results of processing," not source data.

**What it does, in order:**
1. **Resolve everything live** — every folder ID and the Apps Script project's Drive file (found by searching inside the root folder for a `mimeType='application/vnd.google-apps.script'` file, since `deploy.sh` reparents it there on creation) are looked up fresh via `gws`, never read from local `.deploy-state/`. This means `undeploy.sh` works even against an instance whose local state was lost (e.g. a fresh checkout) — the instance only needs to still exist in Drive under its name.
2. **No such instance?** If no Drive folder matches `<name>` at Drive root, it prints that and exits `0` — safe to run again on an already-removed instance.
3. **Show a summary and confirm** — item counts for `ARCHIVE/`, `INBOX/`, `OUTBOX/`, `PROCESSING/PENDING_TRIAGE/`, `PROCESSING/MIME_VALIDATED/`, `PROCESSING/PDF_FORMATTED/`, the four `REVIEW/*` folders combined, and `CABINET/`, plus what's about to be preserved vs. trashed. Requires typing `y`/`yes`; anything else (including non-interactive empty input) aborts with nothing changed.
4. **Create the backup folder** — `<name> ARCHIVE backup <YYYY-MM-DD_HHMMSS>` at Drive root (a sibling of where `<name>` itself lived).
5. **Flatten preserved content into it** — recursively walks `ARCHIVE/`, `INBOX/`, `OUTBOX/`, `PROCESSING/PENDING_TRIAGE/`, `PROCESSING/MIME_VALIDATED/`, `PROCESSING/PDF_FORMATTED/`, and each `REVIEW/*` folder (including `PENDING_APPROVAL/`'s nested `<Category>/.../<Year>/` structure, once that exists), moving every file directly into the backup folder with no subfolder hierarchy kept. Each file is renamed `<source>_<original name>` (e.g. `ARCHIVE_statement.pdf`, `REVIEW-PENDING_APPROVAL_notice.pdf`) so its origin is still traceable once flattened. The now-empty folders themselves are left behind for the next step to remove.
6. **Trash the Apps Script project**, if found.
7. **Trash the instance's root folder** — this cascades to everything still under it (the now-empty `INBOX/`/`PROCESSING/`/`ARCHIVE/` shells, plus `CABINET/` and its contents, discarded per the data-safety policy above). Trashing means Drive's recoverable Trash, never a permanent delete (`gws drive files update --json '{"trashed": true}'`, not `files.delete`).
8. **Delete the local `.deploy-state/<slug>/` directory**, if present.

**This never affects any other instance** — see DESIGN.md "Instances are self-contained."

## Ephemeral test cycles (`bin/ci-test.sh`)

The shape a CI/CD job would run — deploy a fresh instance, test it, tear it down, report the result — as one call, usable now for manual QA runs and ready to drop into real CI later (not wired into one yet, see PLAN.md Milestone 6):
```
bin/ci-test.sh -y
```
Prints `PASS` or `FAIL` as the last line of stdout (everything else is on stderr), and exits `0`/`1` to match. With no arguments, it generates a fresh `TEST_FILING_CABINET_<epoch seconds>` name so repeated or parallel runs never collide; both a name and a scenario can be given explicitly:
```
bin/ci-test.sh -y "TEST_FILING_CABINET_1234" ingest
```
`-y` is passed straight through to `deploy.sh`/`undeploy.sh`. Teardown always runs (via a shell `trap`), even if the test step fails, so a failed run can't leave an orphaned instance behind.

**Known limitation:** this can't run fully unattended end-to-end yet. `test/run-tests.sh`'s scenarios (`ingest`/`dedup`/`batch`) need their target instance's Script Properties and `installTriggers()` completed by hand in the Apps Script editor first (per `docs/setup-checklist.md`) — and those are deliberately manual steps (see the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md)), so there's no way to pre-provision them for a brand-new auto-generated name. `test/run-tests.sh`'s readiness check (see `docs/testing-plan.md`) at least fails fast on structural problems (missing folders/Apps Script project) rather than waiting the full timeout for something that can't happen.

## Public repo reminder

This repo is public. Neither `bin/deploy.sh` nor `bin/undeploy.sh` ever writes folder IDs or credentials into a committed file — `.deploy-state/` (config.yaml, clasp.json) and `.clasp.json`/`~/.clasprc.json` are all gitignored/outside the repo. Before committing anything, do a quick `git diff` sanity pass against the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md). There's no automated secret-scanning; this is a manual habit.
