# CLAUDE.md

## Purpose

This repo defines a personal document-filing pipeline: documents from multiple sources (a cloud-enabled OCR scanner, Gmail, manual drops, and a one-time legacy backfill) all land in a single `INBOX`, get validated, deduplicated, archived, classified, and — after a human approval step — filed into a categorized, human-browsable Google Drive "Filing Cabinet." It's built for a family of four, administered by one technical person, and structured as a **folder-presence state machine**: a document's processing state is entirely defined by which Drive folder it currently lives in.

This file is the entry point for any agent (Claude Code session, or the Claude Cowork backfill agent) operating on this repo or the Drive it manages. Read it before making changes.

## Pointers, not duplication

Always read these fresh — never hardcode or memorize their contents, since they're the editable source of truth:

- [DESIGN.md](DESIGN.md) — full architecture and standards
- [PLAN.md](PLAN.md) — milestones, tasks, and progress
- [config/taxonomy.json](config/taxonomy.json) — current categories, subcategories, people/objects
- [config/naming-convention.md](config/naming-convention.md) — the locked `YYYY-MM-DD_Appropriate_Title....ext` rule
- [config/metadata-schema.md](config/metadata-schema.md) — the YAML sidecar's minimum field set
- [docs/setup-checklist.md](docs/setup-checklist.md) — manual one-time setup
- [docs/deploy-runbook.md](docs/deploy-runbook.md) — manual deploy steps
- [docs/backfill-runbook.md](docs/backfill-runbook.md) — how to run the Cowork backfill pass

## Core architecture rule

`Filing Cabinet/ARCHIVE/` is the source of truth. `Filing Cabinet/CABINET/` (the categorized, renamed view — living directly under `Filing Cabinet/`, alongside `INBOX/`, `PROCESSING/`, and `ARCHIVE/`) is a disposable, regenerable derivative of it. **Never treat a `CABINET/` file as the only copy of anything** — if a document isn't also sitting in `ARCHIVE/`, something upstream is broken and should be treated as a bug, not worked around.

## Filing rules

- Folder path construction under the categorized view: `Filing Cabinet/CABINET/{Category}/[{Subcategory}/]{Person_Object}/{Year}/`.
- Dedup by content hash (of normalized extracted text) against what's already in `ARCHIVE/` — never file a duplicate.
- Never delete originals. Move/copy, don't destroy.
- Anything ambiguous (failed OCR, corrupt file, failed classification) goes into the matching `PROCESSING/REVIEW/<issue-class>/` folder with enough context for a human to resolve it — never a best guess.

## Sensitive Data Boundary

**This repo is public on GitHub.** It must never contain sensitive data, in code, comments, config files, sample data, commit messages, or in this file itself. Explicitly prohibited from ever being committed:

- Secrets/credentials of any kind (Gemini API key, OAuth tokens, `.clasprc.json`, the real `apps-script/.clasp.json`).
- Drive folder IDs or any other UUIDs — these live only in Apps Script `PropertiesService.getScriptProperties()`, set manually per `docs/setup-checklist.md`, never in a committed file.
- Real names of family members, relatives, or any specific individuals.
- Names of specific institutions, employers, banks, brokerages, insurers, medical providers, schools, or other named third parties.
- Any actual document content, account numbers, addresses, or other PII — even as an "example" in docs or tests.

**If a task seems to require writing one of the above into a git-tracked file, stop and use a placeholder instead** (e.g. `<FAMILY_MEMBER_1>`, `<BANK_NAME>`), and flag it to the user rather than substituting a real value silently.

This boundary applies even to seemingly harmless debugging/logging code — never commit a real folder ID or name "just to test," even temporarily. Because the repo is public, this is a hard gate on every commit, not a soft guideline.

## Working on this repo

**Build only what the milestone in progress needs, when it needs it.** This repo stayed planning-only through Milestone 0/1; Milestone 2 (see [PLAN.md](PLAN.md)) has now started, so `apps-script/` exists — but only `Config.gs` and `MonitorInbox.gs`, deliberately. Do not scaffold the rest of the eventual pipeline (`OcrValidation.gs`, `Dedup.gs`, `Archiver.gs`, `MetadataExtractor.gs`, `GeminiClassifier.gs`, etc.) ahead of the milestone step that actually needs them — add one piece at a time, in the order PLAN.md lists them, and update PLAN.md's checkboxes as you go.

- Taxonomy changes go in `config/taxonomy.json`, not hardcoded. `Config.gs` is the only file allowed to touch `PropertiesService` directly — don't scatter that access across files.
- No Google Sheets. File-based state (folder location) plus the YAML sidecar should cover every need identified so far — don't introduce a Sheet as a shortcut.
- No CI/CD — deploys are manual, run via `bin/deploy.sh` (see `docs/deploy-runbook.md`).
- The Claude Cowork backfill agent's job is narrow: locate scattered legacy documents elsewhere in Drive, confirm basic sanitization, and drop them into `INBOX/`. It does not classify or file anything itself — the standard pipeline does that, identically for every source.
- **Single deploy/undeploy process.** `bin/deploy.sh` is the one entry point for all provisioning; `bin/undeploy.sh` is the one entry point for all teardown. Don't split either back into per-concern scripts — extend them (and their shared `bin/lib.sh`) instead. Git operations (commit/push) stay outside both — that's a separate concern. See DESIGN.md's Bootstrap Deployment section.
- **`-y`/`--yes` on `deploy.sh`/`undeploy.sh` skips their confirmation prompts** — required for `bin/ci-test.sh` and any other unattended use. Keep both scripts' interactive confirmations as the default when `-y` isn't given.
- **`bin/ci-test.sh`** chains deploy → `test/run-tests.sh` → undeploy for one ephemeral, uniquely-named test instance, always tearing it down (via `trap ... EXIT`) even on failure. It's the shape a future CI job would run — not wired into real CI yet (see PLAN.md Milestone 6). It cannot yet run fully unattended end-to-end: the `inbox-to-outbox` scenario still needs Script Properties + `installTrigger()` done by hand for whatever instance it creates, since those stay deliberately manual (Sensitive Data Boundary above). Don't "fix" this by automating Script Properties without the user explicitly deciding to relax that boundary.
- **`undeploy.sh` never discards `ARCHIVE/`, `INBOX/`, or `PROCESSING/` (including `REVIEW/*`).** Those get flattened into a dated backup folder at Drive root before anything is trashed. Only `CABINET/` (a disposable, regenerable derivative of `ARCHIVE/`) is trashed outright. If you touch `undeploy.sh`, preserve this — it was an explicit, deliberated data-safety requirement, not a default to relax for convenience.
- **Instances are self-contained.** Each filing-cabinet-name deployed via `bin/deploy.sh` gets its own Drive folder tree and its own Apps Script project — never share a Script Properties store, trigger, or `clasp` binding across instances. The per-instance `clasp` binding lives at `.deploy-state/<slug>/clasp.json` (gitignored); `apps-script/.clasp.json` is only ever a scratch pointer to "whichever instance this run is targeting," not a durable record. When touching `bin/deploy.sh`, preserve the property that deploying/removing one instance can never affect another.
- **`gws` auth is opportunistic, `clasp` auth is required.** `gws` supports multiple auth backends (its own keyring login, a credentials file, or a `gcloud`-minted token) — `bin/deploy.sh` only *tries* `gcloud` and passes the token along if it works, and must never treat a missing/unauthenticated `gcloud` as fatal, since plenty of valid setups authenticate `gws` a different way (e.g. `gws auth login`/`gws auth setup`). `clasp` has no such fallback, so its login check is allowed to fail fast. Don't re-couple these two — that exact regression (making the `gcloud` check hard-fail) broke a working `gws`-keyring-only setup once already.
- `MonitorInbox.gs`'s `monitorInbox()` **moves** files (changes their parent folder) rather than making Drive copies, so a file ends up in exactly one place and re-running the trigger never piles up duplicates. Preserve this move-not-copy behavior when this logic gets absorbed into the fuller `DriveIntakeScanner.gs`/`Dedup.gs` design later.
