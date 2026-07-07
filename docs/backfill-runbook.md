# Backfill Runbook (Claude Cowork)

Run this manually, once, after the ongoing pipeline (Milestones 1-2 in [PLAN.md](../PLAN.md)) is live and trusted. It targets pre-existing documents scattered in Google Drive *outside* the managed `Filing Cabinet/` tree — not the ongoing intake sources.

## What Cowork should and shouldn't do

Guided by [CLAUDE.md](../CLAUDE.md), Cowork's job is deliberately narrow. It should **not** classify or file anything itself — the standard automated pipeline does that, identically for every source, so backfilled documents never diverge in behavior from newly-ingested ones.

1. **Locate** legacy documents scattered elsewhere in Drive (outside `Filing Cabinet/` entirely).
2. **Confirm basic sanitization** — the file has, or can get, a usable text layer, and isn't corrupt. Skip or flag anything that can't be sanitized rather than guessing at its content.
3. **Drop sanitized documents into `Filing Cabinet/INBOX/`.** That's it — the standard pipeline (validation, dedup, archiving, metadata, classification, staging) takes it from there.

## Recommended sequence

1. **Dry run first.** Ask Cowork to produce a report of what it intends to move into `INBOX/` before it moves anything, given the likely size of a multi-year backlog. Review the report.
2. **Run in small batches**, not the entire backlog at once, so `DriveIntakeScanner.gs`'s cursor-based batching (see [DESIGN.md](../DESIGN.md)) has a manageable amount to drain per pass, and so review folders don't get overwhelming.
3. **Let the automated pipeline finish each batch** (check `PROCESSING/REVIEW/pending-approval/` and approve as normal) before starting the next batch.

## Idempotency note

Because filing always happens through the same idempotent pipeline (content-hash dedup against `ARCHIVE/`), it's safe to re-run the backfill locate step or accidentally hand Cowork the same file twice — the pipeline will recognize it as already archived and either ignore it or self-heal, never duplicate it.
