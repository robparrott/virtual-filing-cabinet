# Virtual Filing Cabinet

A personal document-filing pipeline: intake from a cloud-enabled OCR scanner, email, and manual drops, all funneled through one inbox, validated, deduplicated, permanently archived, classified, and — after a quick human approval — filed into a categorized, searchable Google Drive "Filing Cabinet." Built for a family of four, run by one technical administrator.

See [DESIGN.md](DESIGN.md) for the full architecture and standards, [PLAN.md](PLAN.md) for milestones and progress, and [CLAUDE.md](CLAUDE.md) for the conventions any agent working on this repo (or the Drive it manages) must follow — including a hard rule that no secrets, folder IDs, or family/institution names ever get committed, since this repo is public.

## Status

Milestone 2 in progress. Milestone 1 (`bin/deploy.sh`) creates the Drive folder skeleton. Milestone 2's first slice, `apps-script/`'s `MonitorInbox.gs`, relocates files from `INBOX` to `PROCESSING/OUTBOX` — no validation, dedup, archiving, or classification yet. See [PLAN.md](PLAN.md) for progress and what's next.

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
│   └── lib.sh                    # shared helpers (sourced by all three, not run directly)
├── apps-script/                 # deterministic pipeline (Milestone 2), managed via clasp
│   ├── .clasp.json.template     # copy to .clasp.json (gitignored) after `clasp create`
│   └── src/                     # clasp's rootDir — manifest lives here, not at the apps-script/ top level
│       ├── appsscript.json      # manifest (scopes, timezone) — clasp reads/pushes from rootDir, not apps-script/
│       ├── Config.gs            # sole Script Properties access point
│       └── MonitorInbox.gs      # monitorInbox(): INBOX → PROCESSING/OUTBOX
├── config/
│   ├── taxonomy.json            # categories, subcategories, people/objects
│   ├── naming-convention.md     # locked file naming rule
│   ├── metadata-schema.md       # YAML sidecar schema
│   └── folder-names.md          # logical Drive folder names (no real IDs)
├── docs/
│   ├── setup-checklist.md       # manual one-time setup
│   ├── deploy-runbook.md        # how bin/deploy.sh works (Drive folders + Apps Script, one script)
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
