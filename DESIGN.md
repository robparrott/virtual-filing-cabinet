# Design

## Overview

This system centralizes document intake (a cloud-enabled OCR scanner, Gmail, manual drops, and a one-time legacy backfill), validates and deduplicates everything through a single inbox, permanently archives validated originals, classifies them with an AI model, and — after a lightweight human approval step — files a renamed copy into a categorized, browsable Google Drive "Filing Cabinet." It's built for a family of four, run by one technical administrator.

The core design decision: **the whole pipeline is a folder-presence state machine.** A document's processing state is entirely encoded by which Drive folder it currently lives in. A processing step is a script that reacts to "a file exists in folder X" and, on success, relocates it (or a copy of it) to folder Y. There is no database, no spreadsheet, no external index tracking state — the folder tree *is* the state.

This is a deliberate dropbox/kappa architecture: one inbox, one processing path, and one permanent archive. The categorized "Filing Cabinet" view is a regenerable derivative of the archive, not the source of truth.

For progress against this design, see [PLAN.md](PLAN.md). For agent operating rules (including the sensitive-data boundary), see [CLAUDE.md](CLAUDE.md).

## Principles

- **`ARCHIVE/` is the source of truth.** Every file `OcrValidation.gs` sees gets an unconditional, untouched copy in `ARCHIVE/ORIGINAL/` — regardless of whether sanitization succeeds — and any file that is (or becomes) a valid, searchable PDF also gets a copy in `ARCHIVE/PDFs/`. This is not "as-is original bytes only" as this project first assumed: sanitization may need to OCR or reformat a document into a searchable PDF, so `ARCHIVE/` holds both forms, in two separate subdirectories, side by side. A document not sitting in `ARCHIVE/` is a bug — see CLAUDE.md's core architecture rule. (`Dedup.gs` doesn't exist yet, so nothing here checks for or skips duplicates — re-ingesting the same document currently just archives it again. That's a known, deliberately deferred gap, not an oversight — see PLAN.md.)
- **`CABINET/` (the categorized, renamed view) is disposable and regenerable.** It's a top-level folder alongside `INBOX/`, `PROCESSING/`, and `ARCHIVE/`, containing the category tree. It must be re-derivable at any time by taking everything in `ARCHIVE/` and replaying it back through `INBOX/`.
- **Idempotent by content hash.** Re-ingesting a document already in `ARCHIVE/` is recognized and handled as either *ignore* (already filed correctly) or *self-heal* (regenerate the missing categorized copy from the archive + its recorded classification, no re-review needed). Rebuilding the entire categorized view is this same mechanism applied at bulk scale — there is no separate "rebuild" code path.
- **Bulk-safe ingest ships before classification.** The ability to scan/drop a large batch of documents in and have them safely validated, deduped, and archived exists independently of — and before — any AI classification. Classification is a separate, independently re-runnable stage.
- **Human review is folder-based, not a spreadsheet.** A human reviews by looking in specific per-issue-class folders (or a staged "pending approval" folder) and moving files with Drive's native UI. No Google Sheet or other external index is used — file-based state plus a metadata sidecar per document covers every need identified so far.
- **Every document gets a metadata sidecar (YAML)**, written while it's being processed, deliberately structured so a future agent can answer fiscal/insurance/property questions without re-OCRing anything. This lives alongside the document as it moves through `PROCESSING/` — not yet implemented (`MetadataExtractor.gs` doesn't exist), and never written into `ARCHIVE/` once it is.
- **Avoid premium/paid services unless they're a clear accelerator.** No Document AI/Vision API, no paid Vertex AI, no Workspace admin features — standard per-user OAuth and free-tier Gemini throughout v1.
- **Observability is folder health, not a monitoring stack.** A transient folder (`INBOX/`, anything under `PROCESSING/`) that isn't draining, or an issue-class folder that's accumulating, is itself the alert. A lightweight periodic count-log is enough for v1 — no external monitoring tool, no custom Log sheet/file. Apps Script's built-in execution logging (the Executions view) is sufficient for debugging individual runs.

## Drive Structure

```
Filing Cabinet/                                                    [root]
  INBOX/                                                           [transient] single canonical dropbox — every source lands here
  PROCESSING/
    OUTBOX/                                                        [transient] validated + deduped; metadata YAML written here; "ready to file"; output of the non-AI steps
    REVIEW/
      no-text-layer/                                               [transient] issue-class outbox — no usable text, or contains an embedded image (never auto-OCR'd — see OcrValidation.gs)
      corrupt-file/                                                [transient] issue-class outbox — file unreadable/corrupt
      classification-failed/                                       [transient] issue-class outbox — Gemini call malformed or errored after retry
      pending-approval/<Category>/[<Subcategory>/]<Person-Object>/<Year>/   [transient] AI-classified, staged at its proposed final path+name, awaiting a human to move it up into CABINET
  ARCHIVE/
    ORIGINAL/                                                        [PERMANENT] every file OcrValidation.gs sees, untouched, unconditionally
    PDFs/                                                             [PERMANENT] the sanitized/validated searchable PDF, whenever one exists
  CABINET/<Category>/[<Subcategory>/]<Person-Object>/<Year>/        [PERMANENT] human-browsable, renamed, categorized view — regenerable at any time from ARCHIVE
  <root name> (Apps Script project file)                            [PERMANENT] the deployed apps-script/ code — not a folder, a script file; see note below
```

`CABINET/` is a top-level folder alongside `INBOX/`, `PROCESSING/`, and `ARCHIVE/`. Category folders (`Tax/`, `Financial-Investment/`, `Insurance/`, etc. — see [config/taxonomy.json](config/taxonomy.json)) live directly under it.

The Apps Script project (`apps-script/` in this repo, pushed via `clasp`) is itself a Drive file — a standalone script's `scriptId` **is** its Drive file ID. `bin/deploy.sh` moves it into the Filing Cabinet root right after creating it, so it sits alongside `INBOX/`/`PROCESSING/`/`ARCHIVE/`/`CABINET/` in Drive rather than loose at the top of My Drive (where `clasp create` puts new projects by default). This is purely organizational — the code doesn't need to live there for the pipeline to work, since it addresses folders by their Script Property IDs regardless of where the script file itself sits.

Real Drive folder IDs are never committed — see [config/folder-names.md](config/folder-names.md) and [docs/setup-checklist.md](docs/setup-checklist.md).

"`Filing Cabinet`" above is a placeholder for whatever root name you actually deploy under — `bin/deploy.sh` takes it as a required argument, not a fixed value. Pick a name that doesn't collide with anything already in your Drive; the docs use `Virtual Filing Cabinet` as the example specifically to avoid colliding with a pre-existing, unrelated folder someone might already have named `Filing Cabinet`.

**Sources feeding INBOX** — some are outside our control over their own storage location, so an aggregation step normalizes them into one inbox:

```
SOURCES (external landing zones we don't control the location of)
  [transient] Scanner's own cloud-service Drive folder — vendor decides this path, not us
  [transient] Gmail "ToFile" label — logical source (messages), not a Drive folder
  [transient] Manual drops directly into INBOX (fully under our control already)
        │
        ▼  SourceAggregator.gs (time trigger): pulls every vendor/source landing zone into ↓
Filing Cabinet/INBOX/                                              [transient]
```

## Bootstrap Deployment

`bin/deploy.sh` is the single entry point that stands up everything: the Drive folder skeleton (via [`gws`](https://github.com/googleworkspace/cli)) and the `apps-script/` Apps Script project (provisioned via `clasp` on first run, code pushed via `clasp push` every run). One required argument (the target folder name); safe to re-run any time — it looks up/reuses what already exists rather than duplicating. It is automation, not a credential manager, and it never opens a browser or triggers a login itself — but the two auth dependencies aren't treated identically: `gws` supports several auth backends (its own keyring login via `gws auth login`/`gws auth setup`, a credentials file, or a `gcloud`-minted token), so `bin/deploy.sh` only *opportunistically* passes it a `gcloud` Application Default Credentials token if one exists, and otherwise leaves `gws` to use whatever it's already configured with — never a hard requirement. `clasp`, by contrast, has no such fallback, so its login check does fail fast with the exact command if missing. See [docs/deploy-runbook.md](docs/deploy-runbook.md) for exact usage and [docs/setup-checklist.md](docs/setup-checklist.md) for the handful of steps it deliberately leaves manual (the one-time logins, Script Properties, the first trigger authorization).

**Terraform was considered and rejected for this.** No official Google or HashiCorp provider manages Drive files/folders (HashiCorp's `googleworkspace` provider only covers Admin SDK resources — users, groups, domains). The only providers that do (`hanneshayashi/gdrive`, `hkak03key/gdrive`) are small, unmaintained community projects, and the more capable one requires a service account with domain-wide delegation configured via the Workspace Admin Console — exactly the admin-heavy setup this project's principles already rule out. A ~10-folder tree created once doesn't need Terraform's state/plan machinery anyway; `bin/deploy.sh`'s own idempotent find-or-create logic covers it.

**Single deploy/undeploy process (principle).** All provisioning goes through `bin/deploy.sh`; all teardown goes through its counterpart, `bin/undeploy.sh` — not scattered per-concern scripts or manual sequences. Both source shared logic from `bin/lib.sh` (slugify, auth, folder lookups) so they can't silently drift apart. `deploy.sh` deliberately does *not* absorb git operations (committing/pushing this repo) — that's a distinct concern (source history) from deploying the Drive/Apps Script infrastructure itself.

**`bin/undeploy.sh` and data safety.** Tearing down an instance is not "delete everything" — `ARCHIVE/`, `INBOX/`, and everything under `PROCESSING/` (including its `REVIEW/*` subfolders) hold documents that are either the permanent source of truth or simply haven't finished being processed yet, and none of that is safe to discard. Only `CABINET/` is discardable, since it's explicitly a disposable, regenerable derivative of `ARCHIVE/` (see Principles above) — it's "the results of processing," not source data. So `undeploy.sh`:
1. Creates a new, flat folder at Drive root, `<name> ARCHIVE backup <timestamp>`.
2. Recursively moves every file (not folder) out of `ARCHIVE/`, `INBOX/`, `PROCESSING/OUTBOX/`, and all four `PROCESSING/REVIEW/*` folders into that one flat backup folder — no subfolder hierarchy preserved, each file renamed with a source prefix (e.g. `ARCHIVE_`, `REVIEW-pending-approval_`) for traceability. This also correctly drains `pending-approval/`'s nested `<Category>/.../<Year>/` structure once that exists.
3. Trashes (Drive's recoverable Trash, never a permanent delete) the Apps Script project, `CABINET/`, and the rest of the now-emptied instance folder tree — trashing the root folder cascades to everything still under it.
4. Removes the local `.deploy-state/<slug>/` directory.

It always resolves folders and the Apps Script project by live Drive lookup (by name, and by searching inside the root folder for the reparented script — see Bootstrap Deployment above) rather than trusting local state, so it works even against an instance whose `.deploy-state/` was never populated locally. It shows item counts and asks for confirmation before doing anything.

**`-y`/`--yes`.** Both `deploy.sh` and `undeploy.sh` accept this to skip their respective interactive confirmation (root-name collision; teardown confirmation) — needed for any unattended/scripted use, since a confirmation prompt with no attached terminal just hangs forever. Interactive use should still leave it off.

**Ephemeral test cycles (`bin/ci-test.sh`).** Wraps deploy → `test/run-tests.sh` → undeploy into one call, generating a unique `TEST_FILING_CABINET_<epoch>` name if none is given, and always tearing the instance down (via a trap) even if the test step fails — so a failed run never leaves an orphaned instance behind. This is the shape a CI/CD job would run, but isn't wired into any actual CI system yet (see PLAN.md Milestone 6). One real gap blocks fully unattended use today: the `inbox-to-outbox` scenario needs its Script Properties and `installTrigger()` done by hand in the Apps Script editor for whatever instance name gets used, and those are deliberately manual steps (see CLAUDE.md Sensitive Data Boundary) — there's no way around that yet for a brand-new, auto-generated ephemeral instance.

**`test/run-tests.sh`'s readiness check.** Before running any scenario, it confirms the instance's folder tree and Apps Script project actually exist (live Drive lookups, same technique as `undeploy.sh`) and fails immediately with a clear message if not — rather than discovering the problem only after waiting out the full timeout. It's a structural check only: Script Properties and installed triggers aren't visible via the Drive API, so it can't confirm those — if they're missing, the scenario itself will still time out, just not as fast as a missing folder would be caught.

**Instances are self-contained (principle).** Each `<filing-cabinet-name>` passed to `bin/deploy.sh` is a fully independent instance: its own Drive folder tree and its own Apps Script project (own triggers, own Script Properties). Instances can be deployed and run concurrently, and removing one — its Drive folders plus its Apps Script project — never affects any other. Nothing about one instance's operation depends on another instance existing.

The one nuance: `clasp` only ever recognizes a single `.clasp.json` in the current directory, so managing multiple instances' Apps Script bindings from one repo checkout needs a small mechanism — `bin/deploy.sh` keeps each instance's real `scriptId` binding at `.deploy-state/<slug>/clasp.json` (gitignored, `<slug>` derived from the instance name) and copies the right one into `apps-script/.clasp.json` at the start of each run before touching `clasp`. `apps-script/.clasp.json` itself is just a scratch "currently active" pointer, never a source of truth about which instance was last deployed.

`bin/deploy.sh` also writes `.deploy-state/<slug>/config.yaml` — every folder ID plus the Apps Script `scriptId` it just reported to the terminal, persisted as structured YAML rather than only ever appearing in scrollback. This is for other tooling/scripts to consume (a plain, parseable record of one instance's IDs), not a dependency `undeploy.sh` itself relies on — see above, `undeploy.sh` always re-resolves everything live. It's also not a Script Properties substitute: those still get set by hand in the Apps Script editor (see Sensitive Data Boundary in `CLAUDE.md`) — `config.yaml` just makes the values easier to find than scrolling back through `deploy.sh`'s terminal output.

The explicit exception: anything hardcoded on the far side of a third-party tool — e.g. wherever a scanner's cloud service itself deposits files — is not instance-scoped, since that's outside this project's control. That landing zone still has to be manually pointed at the right instance's `INBOX/` (see `docs/setup-checklist.md`), and isn't something `deploy.sh` can encapsulate.

## Full Pipeline / State Diagram

Every "(time trigger)" below is a `ScriptApp` time-driven trigger, polling on a fixed interval — Apps Script has no native "file added to this Drive folder" event trigger (unlike `onEdit`/`onFormSubmit` for Sheets/Forms), so polling is the mechanism throughout, not a stopgap for just one module. `MonitorInbox.gs` currently polls every 1 minute (the tightest interval `ScriptApp.everyMinutes()` allows — valid values are 1/5/10/15/30). A true push-based alternative exists (Drive `watch()`/webhooks) but needs a Web App deployment, request verification, and channel-renewal logic — deliberately out of scope; this project has no Web App at all today (see `docs/deploy-runbook.md`'s note on why `clasp push` alone is the full deploy mechanism).

```
Filing Cabinet/INBOX/                              [transient]
        │  DriveIntakeScanner.gs (time trigger, cursor-based batching for large drops)
        ▼
OcrValidation.gs  (implemented — validates two things per file: searchable, and a PDF;
                    also does ARCHIVE/ archiving directly — see note below)
   0. Unconditionally, before anything else: copies the untouched incoming file as-is
      into ARCHIVE/ORIGINAL/ — every file, whether sanitization below succeeds or not.
   1. Already a searchable PDF with NO embedded image (checked via a Drive Docs
      conversion, plus a structural check confirming no image XObject is present)
      → no-op passthrough (the common case for born-digital PDFs).
   2. Non-PDF, non-image with real extractable text (Word doc, HTML) → auto-converted
      to PDF (Drive Docs conversion + export as PDF).
   3. Any PDF or image containing an embedded image → ALWAYS routes to
      PROCESSING/REVIEW/no-text-layer/, regardless of whether Drive's conversion finds
      text. No OCR auto-fix is attempted for image content — deliberately rejected
      after live testing: Drive's PDF/image-to-Doc conversion recognizes text from
      images regardless of the `ocr` flag (confirmed directly, so "found text" can't
      mean "already has its own text layer" once an image's involved), and exporting
      that OCR'd Doc back to PDF visibly alters the page (image resized/repositioned,
      recognized text appended below it as separate flowing content) rather than
      adding an invisible text layer over the original scan. See OcrValidation.gs's
      header comment for the full reasoning. This is the primary real-world case
      (scanner output) — currently always going to human review, a known, deliberate
      limitation, not an oversight.
   4. Whichever of #1/#2 produced a valid searchable PDF → that PDF is copied into
      ARCHIVE/PDFs/ and also placed into PROCESSING/OUTBOX/.
   5. No usable text (non-image case), unreadable/corrupt, or an unsupported mime type
      → routes to PROCESSING/REVIEW/no-text-layer/ or corrupt-file/ respectively. Step
      #0 still ran, so the original is archived either way — only the ARCHIVE/PDFs/
      copy and the OUTBOX/ placement are skipped.
   NOTE ON ORDERING: this deliberately moves ARCHIVE/-writing earlier than the diagram
   below originally planned (into OcrValidation.gs, ahead of Dedup.gs/Archiver.gs) — an
   explicit, later decision, not the original design. No dedup check exists yet, so
   re-ingesting an already-archived document currently just archives/processes it again;
   Dedup.gs (below) will need to check ARCHIVE/ up front and skip re-archiving once it's
   built, and Archiver.gs's original job (moving a validated file into ARCHIVE/) is now
   largely already done here — its remaining scope needs revisiting once Dedup.gs exists.
        │ (usable text)
        ▼
Dedup.gs (not yet built) — content hash (SHA-256 of normalized extracted text) vs. hash
   embedded in ARCHIVE filenames. Per the note above, this now needs to run BEFORE
   OcrValidation.gs's archiving step (not after, as originally planned) to actually
   prevent duplicate archiving — today it doesn't exist, so nothing dedups yet:
   • no match anywhere in ARCHIVE          → NEW: continue ↓
   • match + CABINET copy still present    → IGNORE: log only, delete the redundant INBOX copy, no folder/file changes
   • match + CABINET copy missing/absent   → SELF-HEAL: regenerate the CABINET copy directly from the ARCHIVE
                                              original + its previously recorded classification — no re-classification,
                                              no human review (already approved once). Exactly where that
                                              classification record lives long-term is an open detail — see
                                              Idempotency section below.
        │ (NEW only)
        ▼
Filing Cabinet/ARCHIVE/{ORIGINAL,PDFs}/             [PERMANENT] populated directly by
                                                     OcrValidation.gs above (see note) —
                                                     Archiver.gs's remaining scope (if
                                                     any, beyond what's already done) is
                                                     an open detail for when Dedup.gs is designed
        │
        ▼
MetadataExtractor.gs — writes a YAML metadata file (see config/metadata-schema.md) into
                        PROCESSING/OUTBOX/, next to the working copy — never into ARCHIVE/
        │
        ▼
Filing Cabinet/PROCESSING/OUTBOX/                  [transient] "ready to file" — output of all non-AI steps
        │  GeminiClassifier.gs (time trigger)
        ▼
   • malformed/erroring response → PROCESSING/REVIEW/classification-failed/
   • parsed OK (even if low confidence — still staged, just flagged in the YAML) → ↓
Filing Cabinet/PROCESSING/REVIEW/pending-approval/<Category>/.../<Year>/   [transient] renamed copy staged here
        │  human inspects, then moves the file (Drive UI) up into the matching path under CABINET —
        │  this move IS the approval action, nothing else is required
        ▼
Filing Cabinet/CABINET/<Category>/.../<Year>/      [PERMANENT] regenerable, human-browsable
        │  ReconcileCabinet.gs (time trigger): notices the new arrival and records filed_path/filed_date
        │  (persistence mechanism TBD — not written into ARCHIVE/)
        ▼
      done
```

## Idempotency / Kappa Replay Model

**Idempotency key (planned, not yet implemented):** SHA-256 hash of the normalized extracted text, embedded directly in each archived file's name under `ARCHIVE/` — this makes `ARCHIVE/` itself a self-indexing dedup store for the new/ignore/self-heal check below; no separate index/database/sheet is needed. **Current gap:** `OcrValidation.gs` archives files under their plain original name today (no hash embedded), since it archives ahead of `Dedup.gs` and no hash-naming scheme exists yet — two different source documents that happen to share a filename could collide in `ARCHIVE/ORIGINAL/`/`ARCHIVE/PDFs/` until `Dedup.gs` introduces real hash-based naming and dedup. Not a silent risk to ignore, just not built yet.

**Three-way branch, evaluated in `Dedup.gs` after validation succeeds:**

1. **New** — hash not found anywhere in `ARCHIVE/` → proceeds through archiving → metadata → classification → staged approval.
2. **Ignore** — hash found, and a corresponding `CABINET/` file still exists → redundant re-ingestion. Delete/skip the incoming `INBOX/` copy, log it, nothing else changes.
3. **Self-heal** — hash found, but no corresponding `CABINET/` file exists → regenerate it directly from the `ARCHIVE/` original plus its previously recorded classification. No re-classification call, no human review.

Where "previously recorded classification" is persisted once a document is filed (so self-heal has something to read after the transient `PROCESSING/` metadata YAML is gone) is an open detail, deliberately left for a later milestone to decide — not pinned down now.

**Bulk rebuild is not a special mode** — it's branch 3 applied to every file in `ARCHIVE/` at once: take everything in `ARCHIVE/`, drop copies into `INBOX/`, and the pipeline regenerates the entire `CABINET/` tree. Anything never successfully classified simply falls into the "new" branch again.

**Bulk-batch handling:** Apps Script time-driven triggers have a ~6-minute execution limit, so `DriveIntakeScanner.gs` processes `INBOX/` in bounded batches using a persisted cursor (a Script Property tracking the last-processed file ID/timestamp), draining a large bulk drop across multiple scheduled runs.

## Classification Contract with Gemini

Called via `UrlFetchApp` against the Gemini API, with the API key read from `PropertiesService.getScriptProperties().getProperty('GEMINI_API_KEY')`. The request includes the taxonomy JSON, the extracted OCR text (truncated to a safe budget), and filename/source hints. Expected response:

```json
{
  "category": "Tax",
  "subcategory": "1099s",
  "person_object": "<FAMILY_MEMBER_1>",
  "year": 2025,
  "document_date": "2025-03-14",
  "short_description": "Brokerage 1099 DIV",
  "confidence": 0.92,
  "is_uncertain": false
}
```

`document_date` is best-effort only — see [config/naming-convention.md](config/naming-convention.md). Malformed JSON or out-of-taxonomy values route to `PROCESSING/REVIEW/classification-failed/`; a parsed-but-low-confidence result still gets staged into `pending-approval/`, flagged via `classification_confidence` in the YAML.

Gemini (not Claude) is used for this per-document classification call because it's within the same Google ecosystem as Drive/Gmail/Apps Script and has a free tier suitable for this volume. The separate one-time legacy backfill (below) uses Claude Cowork — a distinct tool for a distinct, one-off job.

## Backfill Phase (Claude Cowork)

Run manually, once the ongoing pipeline is live and trusted, against pre-existing Drive documents scattered outside the managed `Filing Cabinet/` tree. Guided by [CLAUDE.md](CLAUDE.md). Cowork's job is deliberately narrow — it does not classify or file anything itself:

1. Locate legacy documents scattered elsewhere in Drive.
2. Confirm basic sanitization (has or can get a usable text layer, isn't corrupt); skip/flag anything that can't be sanitized rather than guessing.
3. Drop sanitized documents into `Filing Cabinet/INBOX/` — the standard pipeline handles the rest identically to any other source.

A dry-run pass (a report of what Cowork intends to move) is recommended before committing real moves. See [docs/backfill-runbook.md](docs/backfill-runbook.md).

## Future: Agent-Queryable Fiscal Layer

Because every document gets a structured metadata YAML while it's processed, a future agent could answer questions like "what did we pay for property insurance last year" by scanning recorded metadata rather than re-OCRing PDFs — provided that metadata's long-term persistence (see Idempotency section above) ends up somewhere queryable once a later milestone decides where it lives.

## Standards

Detailed, individually-editable standards live alongside config, not duplicated here:

- [config/naming-convention.md](config/naming-convention.md) — the locked `YYYY-MM-DD_Appropriate_Title....ext` filing name format.
- [config/metadata-schema.md](config/metadata-schema.md) — the YAML sidecar's minimum field set.
- [config/taxonomy.json](config/taxonomy.json) — categories, subcategories, people/objects (the editable source of truth for classification).
- [config/folder-names.md](config/folder-names.md) — logical Drive folder names and which Script Properties hold their real IDs.
- [CLAUDE.md](CLAUDE.md) — agent operating rules, including the sensitive-data boundary (this repo is public).

## Repo Layout

See [README.md](README.md) for the directory tree and where each piece lives.
