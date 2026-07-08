# Plan

Tracks milestones, tasks, and progress for the Virtual Filing Cabinet build. See [DESIGN.md](DESIGN.md) for the architecture these milestones implement.

## Milestone 0 — Planning

Docs and config only.

- [x] `config/taxonomy.json` starter content
- [x] `CLAUDE.md`, `DESIGN.md`, `PLAN.md`, `README.md`
- [x] `config/naming-convention.md`, `config/metadata-schema.md`, `config/folder-names.md`
- [x] `docs/setup-checklist.md`, `docs/deploy-runbook.md`, `docs/backfill-runbook.md`, `docs/testing-plan.md`
- [x] Public GitHub repo created and pushed

## Milestone 1 — Deploy the Filing Cabinet folder structure

Simple and small on purpose: `bin/deploy.sh`, that calls the Drive API via [`gws`](https://github.com/googleworkspace/cli) (the Google Workspace CLI, authenticated through `gcloud`) to create the folder skeleton, idempotently. The script requires exactly one argument (the filing cabinet name) and prints usage if it's missing. Terraform was reviewed and rejected for this — see DESIGN.md's Bootstrap Deployment section. The outcome is a skeleton filing cabinet at the target location. (`bin/deploy.sh` has since grown to also provision the Apps Script project — see Milestone 2 — since we want a single deploy/undeploy process rather than separate scripts per concern; see DESIGN.md's "Single deploy/undeploy process" principle.)

- [x] `bin/deploy.sh` implemented (idempotent find-or-create for every folder in the tree; required name argument with usage text)
- [x] `docs/setup-checklist.md` and `docs/deploy-runbook.md` updated for the `gcloud`/`gws`/`jq` workflow
- [x] Instance encapsulation: each `<filing-cabinet-name>` gets its own Drive folder tree and its own Apps Script project binding (`.deploy-state/<slug>/clasp.json`, gitignored) — deployable/removable independently, no shared state across instances except third-party-tool landing zones outside our control (see DESIGN.md "Instances are self-contained")
- [x] `bin/lib.sh` extracted (slugify, require_cmd, setup_gws_auth, lookup_folder) — shared by `deploy.sh` and `undeploy.sh` so they can't drift apart
- [x] `bin/deploy.sh` writes `.deploy-state/<slug>/config.yaml` — every folder ID + the Apps Script `scriptId`, structured YAML for other tooling to consume, refreshed every run
- [x] `bin/undeploy.sh` implemented — tears down an instance (Drive folder tree + Apps Script project), always resolving everything live so it works even without local `.deploy-state/`. Preserves `ARCHIVE/`, `INBOX/`, and all of `PROCESSING/` (including `REVIEW/*`) by flattening them into a dated backup folder at Drive root; only `CABINET/` (disposable/regenerable) is trashed along with the rest. Everything removed is trashed, not permanently deleted.
- [x] Deploy mechanism verified end-to-end against a disposable test instance: `bin/deploy.sh` ran against the real Drive account and produced a tree matching [DESIGN.md](DESIGN.md)'s Drive Structure section
- [ ] Run `./bin/deploy.sh "Virtual Filing Cabinet"` (the real production instance) against the real Drive account and confirm the tree matches DESIGN.md's Drive Structure section
- [ ] Re-run `./bin/deploy.sh "Virtual Filing Cabinet"` a second time and confirm it's a no-op (idempotency check)
- [ ] Deploy a second, differently-named instance from the same checkout and confirm both instances' Apps Script bindings survive re-deploys without clobbering each other
- [ ] Run `./bin/undeploy.sh "Virtual Filing Cabinet"` against a real (test) instance with files in INBOX/ARCHIVE/CABINET and confirm: a correctly-named, flat backup folder appears with everything except CABINET's contents, and the instance + its Apps Script project end up in Drive Trash

## Milestone 2 — Bulk-safe-ingest (no AI)

End-to-end from any landing zone to a permanent, deduped `ARCHIVE/` entry sitting in `PROCESSING/OUTBOX/`. Ships before any classification exists — lets the user safely scan in a large backlog of paper immediately. Building it incrementally, starting with the simplest possible slice rather than all at once:

- [x] `apps-script/` project scaffolded (`appsscript.json` manifest, `.clasp.json.template`, `Config.gs` as the sole `PropertiesService` access point)
- [x] `MonitorInbox.gs` implemented — first slice: `monitorInbox()` just relocates every file in `INBOX` to `PROCESSING/OUTBOX` (a Drive move, not a duplicate-creating copy) plus `installTrigger()` to wire it up on a 1-minute time trigger (the tightest polling interval Apps Script allows — no native "file added to folder" event trigger exists). No validation, dedup, or archiving yet.
- [x] `bin/deploy.sh` extended to also handle Apps Script project creation and `clasp push` — one script for both Drive folders and Apps Script provisioning. It inherits existing `gcloud`/`clasp` logins rather than triggering them itself (fails fast with the exact command if either is missing).
- [x] `bin/deploy.sh` reparents the newly-created Apps Script project's Drive file into the Filing Cabinet root (once, right after `clasp create`) so it's visible alongside `INBOX/`/`PROCESSING/`/`ARCHIVE/`/`CABINET/` instead of loose at My Drive root
- [x] Manual ab-initio pass against a disposable test instance: `bin/deploy.sh` run, `INBOX_FOLDER_ID`/`OUTBOX_FOLDER_ID` Script Properties set and `installTrigger()` run by hand per [docs/setup-checklist.md](docs/setup-checklist.md) — confirms the two deliberately-manual steps work as documented
- [ ] Run `./bin/deploy.sh "Virtual Filing Cabinet"` (the real production instance), then set Script Properties and run `installTrigger()` per docs/setup-checklist.md
- [x] `test/data/` synthetic fixtures (5 fake appliance receipts across PDF/DOCX/HTML, 4 with corrupted variants) + `test/generate-test-data.py` to (re)generate them, and `test/run-tests.sh` — a real-Drive test harness sharing `bin/lib.sh`
- [x] `test/run-tests.sh` readiness check (confirms folder tree + Apps Script project exist before attempting a scenario, fails fast rather than waiting out the full timeout) + configurable `TEST_TIMEOUT_SECONDS` + clean `PASS`/`FAIL` stdout result
- [x] `-y`/`--yes` added to `deploy.sh`/`undeploy.sh` (skip confirmations for unattended use) and `bin/ci-test.sh` added (deploy → test → undeploy → report, for one ephemeral uniquely-named instance, always torn down even on failure) — the shape a CI job would run; not wired into real CI yet (see Milestone 6). Known gap: still needs Script Properties/`installTrigger()` done by hand per instance, so it can't run fully unattended end-to-end today.
- [x] Manually verified against a disposable test instance: dropped a file in `INBOX` → confirmed it's relocated (not duplicated) to `OUTBOX` within one trigger cycle, byte-identical to the original
- [x] `OcrValidation.gs` implemented — `sanitizeFile_()` validates each file leaving `INBOX` is a searchable PDF: already-valid PDFs with no embedded image pass through unchanged; non-PDF, non-image sources with real text (Word doc, HTML) get auto-converted into a sanitized `<basename>.pdf`; unfixable files route to `PROCESSING/REVIEW/{no-text-layer,corrupt-file}/`. Text-presence check is a real-word heuristic (`hasRealText_`, 5+ four-letter words), not a raw character count — a naive length check let random-byte garbage through. **No auto-OCR for image content (deliberate limitation, not yet solved):** any PDF/image containing an embedded image always routes to `PROCESSING/REVIEW/no-text-layer/`, even if Drive's conversion finds text — confirmed live that Drive recognizes text from images regardless of the `ocr` flag (so a "found text" result can't be trusted once an image's involved), and that exporting the OCR'd Doc back to PDF visibly alters the page (image resized/repositioned, recognized text appended below it) rather than adding an invisible text layer over the original scan. Since scanner output is the primary real-world source, this currently routes most real documents to human review rather than auto-filing them — a known, explicit tradeoff pending a better OCR mechanism, not an oversight.
- [x] `OcrValidation.gs` archives every file it sees: an unconditional, untouched copy into `ARCHIVE/ORIGINAL/` regardless of outcome, plus a copy of the valid/sanitized PDF into `ARCHIVE/PDFs/` whenever one exists. New Script Properties: `REVIEW_NO_TEXT_LAYER_FOLDER_ID`, `REVIEW_CORRUPT_FILE_FOLDER_ID`, `ARCHIVE_ORIGINAL_FOLDER_ID`, `ARCHIVE_PDFS_FOLDER_ID` (see docs/setup-checklist.md); `bin/deploy.sh`/`bin/undeploy.sh` updated for the two new ARCHIVE subfolders. **Known gap, deliberately deferred:** no dedup yet (`Dedup.gs` doesn't exist) — re-ingesting an already-archived document just archives/processes it again; filenames don't embed a content hash yet either, so same-named different documents could collide in ARCHIVE. Real future work, not silently ignored — see DESIGN.md's Idempotency section.
- [ ] Manually verify (or run `test/run-tests.sh "<instance>" sanitize-fixtures`): each `test/data/` fixture type lands where expected (already-valid, image-free PDF unchanged; Word/HTML sanitized into a `.pdf` in OUTBOX; any image-containing PDF routed to `PROCESSING/REVIEW/no-text-layer/`; corrupt variants routed to `PROCESSING/REVIEW/corrupt-file/` or `no-text-layer/`) **and** every processed file appears in both `ARCHIVE/ORIGINAL/` and (when valid) `ARCHIVE/PDFs/`
- [ ] Find a real OCR mechanism for scanned/image documents that doesn't visibly alter the page (an invisible text layer over the original scan, not a reflowed Doc re-render) — without a paid Document AI/Vision API. Until this exists, all scanner output routes to human review; this is the actual primary real-world source per CLAUDE.md's Purpose, so it's a significant gap to close, not a nice-to-have.
- [ ] `Dedup.gs` implemented (new / ignore / self-heal branch; needs to run before `OcrValidation.gs`'s archiving to actually prevent duplicate archiving — see DESIGN.md's Full Pipeline note)
- [ ] `Archiver.gs` — scope now unclear/reduced, since `OcrValidation.gs` already does the ARCHIVE-writing its original job covered; revisit once `Dedup.gs` is designed
- [ ] `MetadataExtractor.gs` implemented (writes metadata YAML into `PROCESSING/OUTBOX/`, never into `ARCHIVE/`)
- [ ] `SourceAggregator.gs` implemented (vendor landing zone → INBOX)
- [ ] `DriveIntakeScanner.gs` implemented (cursor-based batching) — likely absorbs/replaces `MonitorInbox.gs` once real validation/dedup/archiving logic exists
- [ ] Manual verification scenarios pass (see [docs/testing-plan.md](docs/testing-plan.md))

## Milestone 3 — Classification + human filing

`GeminiClassifier.gs` + `ReconcileCabinet.gs`. Runs independently of Milestone 2's ingestion cadence — including against a backlog that piled up in `OUTBOX/`, or reprocessed later if the taxonomy changes.

- [ ] `GeminiClassifier.gs` implemented (prompt, API call, response validation, staging into `pending-approval/`)
- [ ] `SelfHeal.gs` implemented (regenerate the `CABINET/` copy from `ARCHIVE/` + recorded classification)
- [ ] Decide where filed classification metadata persists long-term (not in `ARCHIVE/` — open detail, see DESIGN.md)
- [ ] `ReconcileCabinet.gs` implemented (notice human-approved moves, record filed_path/filed_date)
- [ ] Manual verification scenarios pass, including the idempotency/replay scenarios

## Milestone 4 — Gmail label intake

- [ ] `GmailIntake.gs` implemented (polls `ToFile` label, hands off to the aggregator)
- [ ] Gmail label schema finalized (`ToFile`, `ToFile/Processed`)
- [ ] Manual verification: a labeled test email flows through Milestone 2/3 checks

## Milestone 5 — One-time legacy backfill

- [ ] Dry run with Claude Cowork against a small sample per [docs/backfill-runbook.md](docs/backfill-runbook.md)
- [ ] Full backfill run in batches
- [ ] Spot-check: already-archived documents are correctly skipped, not duplicated

## Milestone 6 — Future (explicitly out of scope until the above ships)

- [ ] Document AI / Vision API OCR upgrade
- [ ] Gmail auto-forward filter (beyond manual labeling)
- [ ] Agent-queryable index over recorded document metadata for fiscal/insurance/property questions
- [ ] CI/CD for deploys, only if the manual runbook becomes burdensome — `bin/ci-test.sh` already has the deploy/test/undeploy shape ready to wire in; the remaining gap is automating (or otherwise working around) the manual Script Properties/`installTrigger()` steps per ephemeral instance
- [ ] `bin/undeploy.sh` — a single script reversing everything `bin/deploy.sh` does (delete/trash the Apps Script project and Drive folder tree), kept just as unified as `deploy.sh` itself — only build this if/when teardown is actually needed
