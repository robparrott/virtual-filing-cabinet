# Virtual Filing Cabinet

A personal document-filing pipeline: intake from a cloud-enabled OCR scanner, email, and manual drops, all funneled through one inbox, validated, deduplicated, permanently archived, classified, and — after a quick human approval — filed into a categorized, searchable Google Drive "Filing Cabinet." Built for a family of four, run by one technical administrator.

See [DESIGN.md](DESIGN.md) for the full architecture and standards, [PLAN.md](PLAN.md) for milestones and progress, and [CLAUDE.md](CLAUDE.md) for the conventions any agent working on this repo (or the Drive it manages) must follow — including a hard rule that no secrets, folder IDs, or family/institution names ever get committed, since this repo is public.

## Status

Milestone 2 in progress. Milestone 1 (`bin/deploy.sh`) creates the Drive folder skeleton — fully verified, see [PLAN.md](PLAN.md). Milestone 2's happy path (states 1-5) is now fully implemented as a chained, stateless functional model — one `processInbox()` trigger, one file-at-a-time chain of small functions, each reading from a single input folder and always moving/writing to exactly one next folder (happy path or a `REVIEW/<REASON>/` dead letter): `apps-script/`'s `Triage.gs` claims a file from `INBOX/` and archives a deduped copy into `ARCHIVE/ORIGINAL/`; `MimeValidation.gs` checks its MIME type against a supported allow-list (PDF/DOCX/HTML); `PdfFormat.gs` converts DOCX/HTML into a real PDF (PDFs pass through unchanged); `TextVerification.gs` detects embedded-image content (never auto-OCR'd — routes to `REVIEW/NO_TEXT_LAYER/` instead), archives the validated PDF into `ARCHIVE/PDFS/` (also deduped), and moves the file into `OUTBOX/`. No stub remains in the happy path. See [DESIGN.md](DESIGN.md)'s state table/diagram for the full chain (states 6-9 still ahead) and [PLAN.md](PLAN.md) for progress and what's next.

## Repo Layout

```
virtual-filing-cabinet/
├── DESIGN.md                    # architecture and standards
├── PLAN.md                      # milestones, tasks, progress
├── CLAUDE.md                    # conventions for any agent working on this repo/Drive
├── bin/
│   ├── deploy.sh                 # single entry point: Drive folders + Apps Script project, idempotent
│   ├── undeploy.sh               # counterpart: tears down an instance, preserving unfiled/archived data
│   ├── ci-test.sh                # deploy -> test -> undeploy an ephemeral instance, reports PASS/FAIL
│   ├── logs.sh                   # pulls Apps Script execution logs for a deployed instance (clasp logs)
│   └── lib.sh                    # shared helpers (sourced by deploy/undeploy/ci-test, not run directly)
├── apps-script/                 # chained, stateless pipeline (Milestone 2), managed via clasp
│   ├── .clasp.json.template     # copy to .clasp.json (gitignored) after `clasp create`
│   └── src/                     # clasp's rootDir — manifest lives here, not at the apps-script/ top level
│       ├── appsscript.json      # manifest (scopes, timezone) — clasp reads/pushes from rootDir, not apps-script/
│       ├── Config.gs            # sole Script Properties access point
│       ├── Pipeline.gs          # processInbox(): the one trigger; runChain_() orchestrates each file
│       ├── Triage.gs            # copyToPendingTriage_(): INBOX → PENDING_TRIAGE, + archiveOriginalIfNew_()
│       ├── MimeValidation.gs    # validateMimeType_(): PENDING_TRIAGE → MIME_VALIDATED, allow-list check
│       ├── PdfFormat.gs         # formatAsPdf_(): MIME_VALIDATED → PDF_FORMATTED, converts DOCX/HTML to real PDF
│       ├── TextVerification.gs  # verifyTextLayer_(): PDF_FORMATTED → OUTBOX, never-auto-OCR image detection, + archivePdfIfNew_()
│       ├── Triggers.gs          # installTriggers(): one-time setup of the processInbox trigger
│       └── Utils.gs             # snapshotFolder_, reviewRoute_, sha256Hex_, findByHashPrefix_
├── config/
│   ├── taxonomy.json            # categories, subcategories, people/objects
│   ├── naming-convention.md     # locked file naming rule
│   ├── metadata-schema.md       # YAML sidecar schema
│   ├── folder-names.md          # logical Drive folder names (no real IDs)
│   └── drive-readmes/           # README.md source content deployed into each Drive folder
│       ├── INBOX.md
│       ├── OUTBOX.md
│       ├── PROCESSING.md
│       └── ARCHIVE.md
├── docs/
│   ├── setup-checklist.md       # manual one-time setup
│   ├── deploy-runbook.md        # how bin/deploy.sh works (Drive folders + Apps Script, one script)
│   ├── gcp-automation-bootstrap.md  # deferred runbook: isolated dev Google account + fuller clasp run automation
│   ├── backfill-runbook.md      # one-time legacy backfill via Claude Cowork
│   └── testing-plan.md          # per-milestone manual verification scenarios
└── test/
    ├── generate-test-data.py    # (re)generates the fixtures below
    ├── requirements.txt          # reportlab/python-docx/Pillow, for the generator only
    ├── data/                     # synthetic fake-receipt fixtures (+ corrupted variants)
    └── run-tests.sh              # real-Drive test harness against a deployed instance
```

## Getting Started

1. Read [DESIGN.md](DESIGN.md).
2. Follow [docs/setup-checklist.md](docs/setup-checklist.md): install prerequisites, then run `./bin/deploy.sh "Virtual Filing Cabinet"` — it handles Drive folders and the Apps Script project in one go.
3. Check [PLAN.md](PLAN.md) for current status and what's next.

To tear an instance down, `./bin/undeploy.sh "Virtual Filing Cabinet"` — see [docs/deploy-runbook.md](docs/deploy-runbook.md) for exactly what it preserves vs. removes.

To test a deployed instance, `test/run-tests.sh "Virtual Filing Cabinet"` — see [docs/testing-plan.md](docs/testing-plan.md).

To run the whole deploy → test → undeploy cycle on a disposable instance in one go (the shape a CI job would use, not wired into one yet), `bin/ci-test.sh -y`.
