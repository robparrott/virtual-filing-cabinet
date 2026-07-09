# Manual One-Time Setup

`bin/deploy.sh` automates almost all of this — see [docs/deploy-runbook.md](deploy-runbook.md) for exactly what it does. What's left here is the small number of steps that are deliberately manual, plus what to do before the very first run.

## Before the first run

1. **Install prerequisites:** [`gws`](https://github.com/googleworkspace/cli) (`npm install -g @googleworkspace/cli`, or `brew install googleworkspace-cli`, or a binary from its releases page), [`gcloud`](https://cloud.google.com/sdk/docs/install), `jq`, and [`clasp`](https://github.com/google/clasp) (`npm install -g @google/clasp`).

2. **Log in, once** — `bin/deploy.sh` inherits these credentials but never triggers the login itself. `clasp login` is required; for `gws`/Drive, pick **one** of the two:
   ```
   clasp login

   # then either:
   gcloud auth application-default login --scopes=openid,https://www.googleapis.com/auth/drive,https://www.googleapis.com/auth/userinfo.email
   # or, if you don't want to use gcloud for this:
   gws auth setup   # or: gws auth login
   ```

3. **Run the deploy script** from the repo root (the name argument is required):
   ```
   ./bin/deploy.sh "Virtual Filing Cabinet"
   ```
   This handles Drive folder creation, Apps Script project creation, and pushing the code — all in one command, safe to re-run any time. See [docs/deploy-runbook.md](deploy-runbook.md) for the full walkthrough and troubleshooting.

## After the first run — two steps `deploy.sh` deliberately leaves manual

4. **Set Script Properties** — in the Apps Script editor: Project Settings → Script Properties. Use the folder IDs `bin/deploy.sh` printed at the end of its run:
   - `INBOX_FOLDER_ID`
   - `OUTBOX_FOLDER_ID`
   - `PROCESSING_PENDING_TRIAGE_FOLDER_ID`
   - `PROCESSING_MIME_VALIDATED_FOLDER_ID`
   - `PROCESSING_PDF_FORMATTED_FOLDER_ID`
   - `REVIEW_NO_TEXT_LAYER_FOLDER_ID`
   - `REVIEW_CORRUPT_FILE_FOLDER_ID`
   - `ARCHIVE_ORIGINAL_FOLDER_ID`
   - `ARCHIVE_PDFS_FOLDER_ID`

   **Never** set these via `clasp`, and never write real values into any committed file — see the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md).

5. **Register the trigger:** in the Apps Script editor, run `installTriggers()` once manually (Apps Script requires this be done interactively for auth the first time). This installs a single 1-minute time-driven trigger for `processInbox` — the tightest polling interval Apps Script allows; there's no native "file added to folder" event trigger (see `DESIGN.md`). All pipeline steps run as one chained function call inside `processInbox`, so this stays the only trigger even as more steps are added later.

   Fully automating steps 4 and 5 is possible but requires a separate OAuth client bootstrap — see [docs/gcp-automation-bootstrap.md](gcp-automation-bootstrap.md) (documented, deliberately deferred, not done yet).

6. **(Optional) Set up `bin/logs.sh` for execution log access** — a smaller, already-implemented win: `./bin/logs.sh "Virtual Filing Cabinet" --project-number <N>` gets `clasp logs` working with just a GCP-project-number lookup, no new OAuth client. See [docs/deploy-runbook.md](deploy-runbook.md#pulling-execution-logs-binlogssh) for the one-time linking step.

## Optional

- **Adjust the timezone** in `apps-script/src/appsscript.json` (`timeZone` field) if `America/New_York` isn't correct for you, then re-run `./bin/deploy.sh "Virtual Filing Cabinet"` to push the change.

## For later milestones (OCR/dedup/classification, Gmail intake) — not needed yet

These apply once the pipeline described in [DESIGN.md](../DESIGN.md) grows past the simple INBOX→OUTBOX move. Don't do these prematurely.

- **Note where your scanner's cloud service actually deposits files.** Vendor cloud-scan services choose their own Drive destination — don't try to redirect it. Record that folder's ID; it becomes a `SourceAggregator` input.
- **Create the Gmail label** `ToFile` (and a reserved `ToFile/Processed` sublabel for future auto-forwarding).
- **Confirm the GCP project backing your Apps Script project**, and enable the **Google Drive API** for it (Cloud Console → APIs & Services → Library) — this is the one remaining manual step; the Apps Script-side "Drive" Advanced Service binding itself is declared in `apps-script/src/appsscript.json`'s `enabledAdvancedServices` and pushed automatically by `bin/deploy.sh`, so it no longer needs a manual editor toggle. Do not enable Document AI or Vision API — see [DESIGN.md](../DESIGN.md) principles on avoiding premium services.
- **Get a Gemini API key** from Google AI Studio (free tier); store it in Apps Script Script Properties, never in a committed file — see the Sensitive Data Boundary in [CLAUDE.md](../CLAUDE.md).
