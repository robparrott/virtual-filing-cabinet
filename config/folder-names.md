# Drive Folder Names (logical reference only — no real IDs here)

This file documents the *logical* names and purpose of every Drive folder the pipeline manages. It intentionally contains **no real Drive folder IDs** — those are secrets-adjacent (see the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md)) and live only in Apps Script Script Properties, set manually per [docs/setup-checklist.md](../docs/setup-checklist.md).

```
Filing Cabinet/                                                    [root]
  INBOX/                                                           [transient] single canonical dropbox
  PROCESSING/
    OUTBOX/                                                        [transient] validated + deduped + metadata-tagged, ready for classification
    REVIEW/
      no-text-layer/                                               [transient] no usable text, or contains an embedded image (never auto-OCR'd — see apps-script/src/OcrValidation.gs)
      corrupt-file/                                                [transient] file unreadable/corrupt
      classification-failed/                                       [transient] Gemini response malformed or errored
      pending-approval/<Category>/[<Subcategory>/]<Person-Object>/<Year>/   [transient] staged, awaiting human approval
  ARCHIVE/
    ORIGINAL/                                                        [PERMANENT] every file OcrValidation.gs sees, untouched, unconditionally
    PDFs/                                                             [PERMANENT] the sanitized/validated searchable PDF, whenever one exists
  CABINET/<Category>/[<Subcategory>/]<Person-Object>/<Year>/        [PERMANENT] regenerable, human-browsable, renamed view
```

## Script Properties that hold the real IDs

Set once via the Apps Script editor's Project Settings → Script Properties (never via `clasp`, never committed):

- `INBOX_FOLDER_ID`
- `OUTBOX_FOLDER_ID`
- `REVIEW_NO_TEXT_LAYER_FOLDER_ID`
- `REVIEW_CORRUPT_FILE_FOLDER_ID`
- `REVIEW_ROOT_ID` (not yet consumed by any script — reserved for `classification-failed/`/`pending-approval/` routing once `GeminiClassifier.gs` exists)
- `ARCHIVE_ORIGINAL_FOLDER_ID`
- `ARCHIVE_PDFS_FOLDER_ID`
- `ARCHIVE_ROOT_ID` (not yet consumed by any script)
- `CABINET_ROOT_ID`
- One property per vendor/source landing zone the `SourceAggregator.gs` pulls from (e.g. `SCANNER_LANDING_FOLDER_ID`)
- `GEMINI_API_KEY`

See [docs/setup-checklist.md](../docs/setup-checklist.md) for how to create the folder tree and populate these.
