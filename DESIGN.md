# Design

## Overview

This system centralizes document intake (a cloud-enabled OCR scanner, Gmail, manual drops, and a one-time legacy backfill), validates and deduplicates everything through a single inbox, permanently archives validated originals, classifies them with an AI model, and — after a lightweight human approval step — files a renamed copy into a categorized, browsable Google Drive "Filing Cabinet." It's built for a family of four, run by one technical administrator.

The core design decision: **the whole pipeline is a folder-presence state machine.** A document's processing state is entirely encoded by which Drive folder it currently lives in. A processing step is a script that reacts to "a file exists in folder X" and, on success, relocates it (or a copy of it) to folder Y. There is no database, no spreadsheet, no external index tracking state — the folder tree *is* the state.

This is a deliberate dropbox/kappa architecture: one inbox, one processing path, and one permanent archive. The categorized "Filing Cabinet" view is a regenerable derivative of the archive, not the source of truth.

For progress against this design, see [PLAN.md](PLAN.md). For agent operating rules (including the sensitive-data boundary), see [CLAUDE.md](CLAUDE.md).

## Principles

- **`ARCHIVE/` is the source of truth.** Every file the pipeline claims from `INBOX/` gets a byte-for-byte, untouched copy in `ARCHIVE/ORIGINAL/`, deduplicated by a SHA-256 content hash embedded in the archived filename (`<hash>__<original filename>`) — so identical content is never archived twice, even under a different name or from a different source (this dedup does not gate the pipeline; the incoming file still proceeds regardless of whether a new archive copy was made). Once the pipeline produces a validated, searchable PDF (a future stage — see the state table below), that also gets a copy in `ARCHIVE/PDFS/`, side by side with `ORIGINAL/`. A document not sitting in `ARCHIVE/` is a bug — see CLAUDE.md's core architecture rule.
- **The pipeline is one chained, stateless function per file, one entry point.** `processInbox()` is the *only* trigger — it runs once per minute, snapshots `INBOX/`, and for every file in that snapshot calls a chain of small, independently-testable transformation functions until the file reaches a terminal state (a `REVIEW/<REASON>/` folder or, eventually, `OUTBOX/`). Every transformation reads from exactly one input folder, claims a file by moving it out of that folder *before* doing any slower work, and always ends by moving/writing the file to exactly one next folder — either the next happy-path state or a `REVIEW/<REASON>/` dead letter. No other folder has its own trigger; nothing but `processInbox()` ever touches a file mid-chain. See "Full Pipeline / State Diagram" below for the concurrency reasoning this enables.
- **`CABINET/` (the categorized, renamed view) is disposable and regenerable.** It's a top-level folder alongside `INBOX/`, `PROCESSING/`, and `ARCHIVE/`, containing the category tree. It must be re-derivable at any time by taking everything in `ARCHIVE/` and replaying it back through `INBOX/`.
- **Idempotent by content hash.** Re-ingesting a document already in `ARCHIVE/` is recognized and handled as either *ignore* (already filed correctly) or *self-heal* (regenerate the missing categorized copy from the archive + its recorded classification, no re-review needed). Rebuilding the entire categorized view is this same mechanism applied at bulk scale — there is no separate "rebuild" code path.
- **Bulk-safe ingest ships before classification.** The ability to scan/drop a large batch of documents in and have them safely validated, deduped, and archived exists independently of — and before — any AI classification. Classification is a separate, independently re-runnable stage.
- **Human review is folder-based, not a spreadsheet.** A human reviews by looking in specific per-issue-class folders (or a staged "pending approval" folder) and moving files with Drive's native UI. No Google Sheet or other external index is used — file-based state plus a metadata sidecar per document covers every need identified so far.
- **Every document gets a metadata sidecar (YAML)**, written while it's being processed, deliberately structured so a future agent can answer fiscal/insurance/property questions without re-OCRing anything. This lives alongside the document as it moves through `PROCESSING/` — not yet implemented (`MetadataExtractor.gs` doesn't exist), and never written into `ARCHIVE/` once it is.
- **Avoid premium/paid services unless they're a clear accelerator.** No Document AI/Vision API, no paid Vertex AI, no Workspace admin features — standard per-user OAuth and free-tier Gemini throughout v1.
- **Observability is folder health, not a monitoring stack.** A transient folder (`INBOX/`, anything under `PROCESSING/`) that isn't draining, or an issue-class folder that's accumulating, is itself the alert. A lightweight periodic count-log is enough for v1 — no external monitoring tool, no custom Log sheet/file. Apps Script's built-in execution logging (the Executions view) is sufficient for debugging individual runs.

## Drive Structure

Every state/folder name is `SCREAMING_SNAKE_CASE`, with documented exceptions for already-established short top-level names (`INBOX`, `OUTBOX`, `ARCHIVE`, `CABINET`, `REVIEW`, `PROCESSING`) which stay as-is rather than being expanded to their full state names.

```
Filing Cabinet/                                                    [root]
  INBOX/                                                           [transient] single canonical dropbox — every source lands here; state TO_INGEST
  OUTBOX/                                                          [transient] top-level, sibling of INBOX — a destination, not a working folder; state TEXT_VERIFIED (not yet populated — see state table below)
  PROCESSING/
    PENDING_TRIAGE/                                                [transient] claimed from INBOX, original archived; not yet triaged by MIME/format — currently as far as the automated pipeline goes; state PENDING_TRIAGE — IMPLEMENTED
    REVIEW/
      NO_TEXT_LAYER/                                                [transient] issue-class dead letter — no usable text, or contains an embedded image (never auto-OCR'd — see notes below)
      CORRUPT_FILE/                                                 [transient] issue-class dead letter — file unreadable/corrupt, or an exception during processing
      CLASSIFICATION_FAILED/                                        [transient] issue-class dead letter — Gemini call malformed or errored after retry (not yet reachable — classification isn't built)
      PENDING_APPROVAL/<Category>/[<Subcategory>/]<Person-Object>/<Year>/   [transient] AI-classified, staged at its proposed final path+name, awaiting a human to move it up into CABINET (not yet reachable)
  ARCHIVE/
    ORIGINAL/                                                        [PERMANENT] every file the pipeline has ever claimed from INBOX, byte-for-byte untouched, deduped by SHA-256 content hash (hash-prefixed filename)
    PDFS/                                                             [PERMANENT] the validated searchable PDF, once produced (not yet populated — see state table below)
  CABINET/<Category>/[<Subcategory>/]<Person-Object>/<Year>/        [PERMANENT] human-browsable, renamed, categorized view — regenerable at any time from ARCHIVE
  <root name> (Apps Script project file)                            [PERMANENT] the deployed apps-script/ code — not a folder, a script file; see note below
```

`CABINET/` is a top-level folder alongside `INBOX/`, `OUTBOX/`, `PROCESSING/`, and `ARCHIVE/`. Category folders (`Tax/`, `Financial-Investment/`, `Insurance/`, etc. — see [config/taxonomy.json](config/taxonomy.json)) live directly under it.

Each Drive folder above (`INBOX/`, `OUTBOX/`, `PROCESSING/`, `ARCHIVE/`) also carries a `README.md`, uploaded/refreshed by `bin/deploy.sh` from `config/drive-readmes/*.md` in this repo, describing the conditions that hold for files found there — read those in Drive itself if you're ever unsure what a file sitting in a given folder means.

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
2. Recursively moves every file (not folder) out of `ARCHIVE/`, `INBOX/`, `PROCESSING/PENDING_TRIAGE/`, and all four `PROCESSING/REVIEW/*` folders into that one flat backup folder — no subfolder hierarchy preserved, each file renamed with a source prefix (e.g. `ARCHIVE_`, `REVIEW-PENDING_APPROVAL_`) for traceability. This also correctly drains `PENDING_APPROVAL/`'s nested `<Category>/.../<Year>/` structure once that exists.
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

`processInbox()` is the *only* trigger in the whole system — a `ScriptApp` time-driven trigger firing every 1 minute (the tightest interval `ScriptApp.everyMinutes()` allows — valid values are 1/5/10/15/30; Apps Script has no native "file added to this Drive folder" event trigger, unlike `onEdit`/`onFormSubmit` for Sheets/Forms, so polling is the mechanism here, not a stopgap for just one module). Every other transformation below is a plain function called from inside that one trigger's chain — not a separate trigger of its own. A true push-based alternative exists (Drive `watch()`/webhooks) but needs a Web App deployment, request verification, and channel-renewal logic — deliberately out of scope; this project has no Web App at all today (see `docs/deploy-runbook.md`'s note on why `clasp push` alone is the full deploy mechanism).

**Why one entry point avoids the concurrency bug this replaced:** with every transformation chained inside a single handler, the only folder any *new* execution of `processInbox` can observe from the outside is `INBOX/` — every `PROCESSING/*` subfolder is only ever touched from inside an already-running chain. That collapses the concurrency question to one place: can two executions of `processInbox` both grab files out of `INBOX/`? They can't, as long as `LockService.getScriptLock()` is held for the *entire* handler run — acquired once, before `INBOX/` is even listed (via `snapshotFolder_`, which reads the folder into a plain array up front rather than iterating a live, mutating `FileIterator`), released only after every file picked up in that pass has reached a terminal state. If execution A is still mid-chain on file 2 of 5 when the next minute's tick fires, execution B's `tryLock()` simply fails (A still holds it) and B logs and exits immediately, having touched nothing — no file is ever visible to two executions at once. (A lock held only per-file, or only around the initial listing, would *not* be sufficient — B could still race A for files A hasn't reached yet.) Each transformation itself stays atomic on top of this: it claims a file by moving it out of its source folder *first*, then does any slower work (e.g. the archive copy) *second*, narrowing the window further even within one execution.

```mermaid
flowchart TD
    INBOX["Filing Cabinet/INBOX/<br/>[transient] TO_INGEST"]
    PENDING_TRIAGE["PROCESSING/PENDING_TRIAGE/<br/>[transient] PENDING_TRIAGE<br/><b>IMPLEMENTED</b> (pass-through only)"]
    MIME_VALIDATED["PROCESSING/MIME_VALIDATED/<br/>[transient] MIME_VALIDATED<br/><b>IMPLEMENTED</b> (pass-through only)"]
    PDF_FORMATTED["PROCESSING/PDF_FORMATTED/<br/>[transient] PDF_FORMATTED<br/><b>IMPLEMENTED</b> (pass-through only)"]
    OUTBOX["Filing Cabinet/OUTBOX/<br/>[transient] TEXT_VERIFIED<br/><b>IMPLEMENTED</b>"]
    METADATA["PROCESSING/METADATA_EXTRACTED/<br/>[transient] METADATA_EXTRACTED<br/>(future, Milestone 3, tentative path)"]
    PENDING_APPROVAL["PROCESSING/REVIEW/PENDING_APPROVAL/.../<br/>[transient] RENAMED<br/>(future, Milestone 3)"]
    CABINET["Filing Cabinet/CABINET/.../<br/>[PERMANENT] FILED<br/>(future, Milestone 3)"]
    ARCHIVE_ORIGINAL[("ARCHIVE/ORIGINAL/<br/>[PERMANENT] hash-deduped<br/><b>IMPLEMENTED</b>")]
    ARCHIVE_PDFS[("ARCHIVE/PDFS/<br/>[PERMANENT] ARCHIVED_AS_PDF<br/><b>IMPLEMENTED</b>, hash-deduped")]
    NO_TEXT_LAYER["REVIEW/NO_TEXT_LAYER/<br/><b>IMPLEMENTED</b> dead letter"]
    CORRUPT_FILE["REVIEW/CORRUPT_FILE/<br/><b>IMPLEMENTED</b> dead letter"]
    CLASSIFICATION_FAILED["REVIEW/CLASSIFICATION_FAILED/<br/>(future, Milestone 3)"]

    INBOX -->|"copyToPendingTriage_() — claim first,<br/>then archiveOriginalIfNew_()"| PENDING_TRIAGE
    PENDING_TRIAGE -.->|"archive copy (skipped if hash<br/>already present — dedup, not a gate)"| ARCHIVE_ORIGINAL
    INBOX -->|"exception during claim/archive"| CORRUPT_FILE

    PENDING_TRIAGE -->|"validateMimeType_() — allow-list:<br/>PDF, DOCX, HTML"| MIME_VALIDATED
    PENDING_TRIAGE -.->|"exception during move"| CORRUPT_FILE
    MIME_VALIDATED -->|"unsupported/unrecognized MIME type"| CORRUPT_FILE

    MIME_VALIDATED -->|"formatAsPdf_() — PDF passthrough;<br/>DOCX/HTML converted via Drive's<br/>Docs-format copy + PDF export"| PDF_FORMATTED
    MIME_VALIDATED -.->|"exception during move"| CORRUPT_FILE
    PDF_FORMATTED -.->|"exception during conversion/move"| CORRUPT_FILE

    PDF_FORMATTED -->|"verifyTextLayer_() — no embedded<br/>image and has usable text"| OUTBOX
    OUTBOX -.->|"archivePdfIfNew_() (hash-deduped,<br/>same tick, before the OUTBOX move)"| ARCHIVE_PDFS
    PDF_FORMATTED -->|"embedded image detected (via converted<br/>Doc's structure) — never auto-OCR'd"| NO_TEXT_LAYER
    PDF_FORMATTED -->|"no usable extractable text"| NO_TEXT_LAYER
    PDF_FORMATTED -.->|"exception during verification"| CORRUPT_FILE

    OUTBOX -.->|"extractMetadata_() — not built yet"| METADATA
    METADATA -.->|"classify_() (Gemini) — not built yet"| PENDING_APPROVAL
    METADATA -.->|"malformed/erroring classification"| CLASSIFICATION_FAILED
    PENDING_APPROVAL -.->|"human moves file via Drive UI —<br/>the move IS the approval"| CABINET

    classDef implemented fill:#2d5,stroke:#141,color:#000
    classDef future fill:#eee,stroke:#999,color:#333,stroke-dasharray: 4 3
    classDef deadletter fill:#f66,stroke:#a00,color:#000
    class INBOX,PENDING_TRIAGE,MIME_VALIDATED,PDF_FORMATTED,OUTBOX,ARCHIVE_ORIGINAL,ARCHIVE_PDFS implemented
    class METADATA,PENDING_APPROVAL,CABINET,CLASSIFICATION_FAILED future
    class NO_TEXT_LAYER,CORRUPT_FILE deadletter
```

**The full happy path (states 1-5) is now implemented for real — no stubs remain in it.** Solid arrows are implemented; dashed arrows are future work (states 6-9), listed here for orientation, not yet built. See `apps-script/src/Triage.gs`'s `copyToPendingTriage_()`/`archiveOriginalIfNew_()`, `apps-script/src/MimeValidation.gs`'s `validateMimeType_()`, `apps-script/src/PdfFormat.gs`'s `formatAsPdf_()`, and `apps-script/src/TextVerification.gs`'s `verifyTextLayer_()`/`archivePdfIfNew_()`. `verifyTextLayer_()` detects embedded-image content by converting the PDF to a scratch Google Doc (same technique `formatAsPdf_()` uses) and checking the resulting Doc's *structure* for inline images — confirmed empirically this session that Drive's PDF-to-Doc conversion embeds a scanned page's image directly into the converted Doc rather than silently OCR-ing it away, so this is a reliable signal without needing to parse raw PDF bytes. Any embedded image, or no usable extractable text, routes to `REVIEW/NO_TEXT_LAYER/` — **never auto-OCR'd**, regardless of whether the source also happened to carry a simulated/embedded text layer (confirmed this session: Drive's conversion recognizes text from images regardless of the `ocr` flag, so "found text" can't be trusted once an image is involved). Once a file clears verification, `archivePdfIfNew_()` writes a hash-deduped copy into `ARCHIVE/PDFS/` (mirroring `archiveOriginalIfNew_()`'s pattern for `ARCHIVE/ORIGINAL/`) *before* the final move into `OUTBOX/`, in the same execution. Because all four links run inside the same `processInbox()` execution, a file never visibly rests in `PENDING_TRIAGE/`, `MIME_VALIDATED/`, or `PDF_FORMATTED/` — it passes through all three in one tick.

**Full state enumeration** (folder-presence state machine — a document's state *is* which folder it's in):

| # | State | Folder path | Status |
|---|-------|-------------|--------|
| 1 | `TO_INGEST` | `INBOX/` (established name, not renamed) | existing |
| 2 | `PENDING_TRIAGE` | `PROCESSING/PENDING_TRIAGE/` | **implemented** (pure pass-through) |
| 3 | `MIME_VALIDATED` | `PROCESSING/MIME_VALIDATED/` | **implemented** (pure pass-through) — `validateMimeType_()` checks a supported allow-list (PDF/DOCX/HTML), unsupported types route to `REVIEW/CORRUPT_FILE/` |
| 4 | `PDF_FORMATTED` | `PROCESSING/PDF_FORMATTED/` | **implemented** (pure pass-through) — `formatAsPdf_()` passes PDFs through unchanged, converts DOCX/HTML to a real PDF via the Advanced Drive Service |
| 5 | `TEXT_VERIFIED` | `OUTBOX/` (established name, not renamed) | **implemented** — `verifyTextLayer_()` rejects embedded-image/no-text content to `REVIEW/NO_TEXT_LAYER/`, archives the validated PDF into `ARCHIVE/PDFS/` (hash-deduped), then moves to `OUTBOX/`. This completes the happy path — states 1-5 are all real now, no stub remains. |
| 6 | `METADATA_EXTRACTED` | `PROCESSING/METADATA_EXTRACTED/` (tentative) | future (Milestone 3) |
| 7 | `RENAMED` | `PROCESSING/REVIEW/PENDING_APPROVAL/...` (established) | future (Milestone 3) |
| 8 | `ARCHIVED_AS_PDF` | `ARCHIVE/PDFS/` (established) | **implemented** alongside state 5 (see above) — listed here for state-number completeness, since it's populated as part of the state-5 transition rather than its own separate link |
| 9 | `FILED` | `CABINET/...` (established) | future (Milestone 3) |

Design decisions carried forward from the retired `OcrValidation.gs` prototype (superseded, not ported — see PLAN.md), now actually re-solved in states 3-5: any PDF or image containing an embedded image should never be auto-OCR'd — confirmed via live testing (both in the original prototype and again this session, via `verifyTextLayer_()`) that Drive's PDF/image-to-Doc conversion recognizes text from images regardless of the `ocr` flag, so "found text" alone can never be trusted to mean "already has a real text layer" once an image is involved; exporting that OCR'd Doc back to PDF visibly alters the page (image resized/repositioned, recognized text appended below it as separate flowing content) rather than adding an invisible text layer over the original scan. This is the primary real-world case (scanner output) and always routes to `REVIEW/NO_TEXT_LAYER/` until a real, non-visually-altering OCR mechanism is found — a known, deliberate limitation, not an oversight (see PLAN.md's still-open OCR-mechanism gap). Word docs and HTML with real extractable text were found safe to auto-convert to PDF via Drive's own Docs conversion — this is exactly what `formatAsPdf_()` does (state 4). State 3's allow-list (`MimeType.PDF`/`MimeType.MICROSOFT_WORD`/`MimeType.HTML`), state 4's conversion mechanism (`Drive.Files.copy(..., {convert: true})` + `Blob.getAs('application/pdf')`), and state 5's image-detection mechanism (`DocumentApp`'s `Body.getImages()` on the converted scratch Doc) were all confirmed against official Apps Script/Drive API references before use, not assumed — notably, `MimeType.MICROSOFT_WORD` is the modern `.docx` type, not the legacy `.doc` one (`MimeType.MICROSOFT_WORD_LEGACY`), and `'application/pdf'` is documented as the one universally-valid `getAs()` conversion target.

`MetadataExtractor.gs` (state 6) will need a metadata YAML sidecar per document (see `config/metadata-schema.md`), written into whatever `PROCESSING/METADATA_EXTRACTED/` ends up being, never into `ARCHIVE/`. `GeminiClassifier.gs` (feeding state 7) is the Classification Contract described further down this document — unaffected by this restructuring, still not built.

## Idempotency / Kappa Replay Model

**Idempotency key — implemented for both ARCHIVE/ subdirectories.** SHA-256 hash of the raw file bytes (`sha256Hex_()` over `Utilities.computeDigest`), embedded directly in each archived file's name (`<hash>__<original filename>`) — this makes `ARCHIVE/` itself a self-indexing dedup store; no separate index/database/sheet is needed. `archiveOriginalIfNew_()` (`apps-script/src/Triage.gs`) does this for the raw, as-ingested bytes into `ARCHIVE/ORIGINAL/`; `archivePdfIfNew_()` (`apps-script/src/TextVerification.gs`) mirrors the same pattern for the final, validated PDF's bytes into `ARCHIVE/PDFS/`, run at state 5 just before the `OUTBOX/` move. Both use `findByHashPrefix_()` (Drive v2 Advanced Service — `DriveApp` alone only supports exact-name lookup) to skip the archive write if a match already exists. **Neither dedup gates or branches the pipeline** — the incoming file still proceeds through the full chain either way; they only prevent redundant copies from piling up in `ARCHIVE/`. The fuller new/ignore/self-heal branching below (based on hash of *normalized extracted text*, and reacting to whether a `CABINET/` copy exists) is still planned, not built — it depends on states not yet implemented (classification, filing).

**Three-way branch (planned, not yet implemented) — will run once text extraction and filing exist:**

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
