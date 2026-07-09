/**
 * The single entry point for all pipeline processing. Only INBOX/ is used to
 * launch processing (per DESIGN.md) — processInbox() runs every file
 * currently in INBOX/ through the full chain of transformations, to
 * completion, in one execution. No transformation logic lives here — this
 * file is orchestration only.
 *
 * Concurrency: the script lock is held for the ENTIRE run, acquired before
 * INBOX/ is even listed and released only after every file picked up in this
 * pass has reached a terminal state. This is what actually prevents the
 * concurrency bug seen this session (the same file processed twice by
 * overlapping executions) — a lock held only per-file, or only around the
 * initial listing, would not be sufficient, since a second execution could
 * still race the first for files it hasn't reached yet. See DESIGN.md for
 * the full reasoning.
 */
function processInbox() {
  var lock = LockService.getScriptLock();
  if (!lock.tryLock(5000)) {
    console.log('processInbox: another execution is already running, skipping this tick');
    return;
  }
  try {
    var files = snapshotFolder_('INBOX_FOLDER_ID');
    for (var i = 0; i < files.length; i++) {
      runChain_(files[i]);
    }
    console.log('processInbox: processed ' + files.length + ' file(s)');
  } finally {
    lock.releaseLock();
  }
}

/**
 * Chains each transformation in sequence for one file. A transformation
 * returns the file to keep chaining, or null if it diverted the file to a
 * REVIEW/<REASON>/ dead-letter folder — in which case the chain stops for
 * that file. This is now the full happy path, states 1-5 (TO_INGEST
 * through TEXT_VERIFIED) — see DESIGN.md's state table for what comes next
 * (states 6-9, not yet built).
 */
function runChain_(file) {
  file = copyToPendingTriage_(file);
  if (!file) { return; }
  file = validateMimeType_(file);
  if (!file) { return; }
  file = formatAsPdf_(file);
  if (!file) { return; }
  file = verifyTextLayer_(file);
  if (!file) { return; }
}
