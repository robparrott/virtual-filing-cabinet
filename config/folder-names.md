# Drive Folder Names (logical reference only — no real IDs here)

This file documents the *logical* names and purpose of every Drive folder the pipeline manages. It intentionally contains **no real Drive folder IDs** — those are secrets-adjacent (see the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md)) and live only in Apps Script Script Properties, set manually per [docs/setup-checklist.md](../docs/setup-checklist.md).

Every state/folder name is `SCREAMING_SNAKE_CASE` — see DESIGN.md's "Naming convention" note. The pre-existing top-level names (`INBOX`, `OUTBOX`, `ARCHIVE`, `CABINET`, `REVIEW`) are kept as short, established names rather than spelled out as full state names.

```
Filing Cabinet/                                                    [root]
  INBOX/                                                           [transient] single canonical dropbox (state: TO_INGEST)
  OUTBOX/                                                          [transient] validated, ready for classification (state: TEXT_VERIFIED) — top-level, sibling of INBOX, not nested under PROCESSING/
  PROCESSING/
    PENDING_TRIAGE/                                                [transient] pure pass-through — copied to ARCHIVE/ORIGINAL/, then straight on to MIME_VALIDATED/ (state: PENDING_TRIAGE)
    MIME_VALIDATED/                                                [transient] pure pass-through — MIME type checked against a supported allow-list (PDF/DOCX/HTML), then straight on to PDF_FORMATTED/ (state: MIME_VALIDATED)
    PDF_FORMATTED/                                                 [transient] pure pass-through — PDFs unchanged, DOCX/HTML converted to a real PDF; text-content verified from here, then straight on to OUTBOX/ or REVIEW/NO_TEXT_LAYER/ (state: PDF_FORMATTED)
    REVIEW/
      NO_TEXT_LAYER/                                               [transient] no usable text, or contains an embedded image (never auto-OCR'd)
      CORRUPT_FILE/                                                [transient] file unreadable/corrupt
      CLASSIFICATION_FAILED/                                       [transient] Gemini response malformed or errored
      PENDING_APPROVAL/<Category>/[<Subcategory>/]<Person-Object>/<Year>/   [transient] staged, awaiting human approval
  ARCHIVE/
    ORIGINAL/                                                        [PERMANENT] every file the pipeline sees, untouched, unconditionally — deduped by content hash (see DESIGN.md Idempotency)
    PDFS/                                                             [PERMANENT] the validated searchable PDF, written at state TEXT_VERIFIED just before the OUTBOX/ move — deduped by content hash, same pattern as ORIGINAL/
  CABINET/<Category>/[<Subcategory>/]<Person-Object>/<Year>/        [PERMANENT] regenerable, human-browsable, renamed view
```

## Script Properties that hold the real IDs

Set once via the Apps Script editor's Project Settings → Script Properties (never via `clasp`, never committed):

- `INBOX_FOLDER_ID`
- `OUTBOX_FOLDER_ID`
- `PROCESSING_PENDING_TRIAGE_FOLDER_ID`
- `PROCESSING_MIME_VALIDATED_FOLDER_ID`
- `PROCESSING_PDF_FORMATTED_FOLDER_ID`
- `REVIEW_NO_TEXT_LAYER_FOLDER_ID`
- `REVIEW_CORRUPT_FILE_FOLDER_ID`
- `REVIEW_ROOT_ID` (not yet consumed by any script — reserved for `CLASSIFICATION_FAILED/`/`PENDING_APPROVAL/` routing once `GeminiClassifier.gs` exists)
- `ARCHIVE_ORIGINAL_FOLDER_ID`
- `ARCHIVE_PDFS_FOLDER_ID`
- `ARCHIVE_ROOT_ID` (not yet consumed by any script)
- `CABINET_ROOT_ID`
- One property per vendor/source landing zone the `SourceAggregator.gs` pulls from (e.g. `SCANNER_LANDING_FOLDER_ID`)
- `GEMINI_API_KEY`

See [docs/setup-checklist.md](../docs/setup-checklist.md) for how to create the folder tree and populate these.
