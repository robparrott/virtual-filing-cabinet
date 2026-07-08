/**
 * Watches Filing Cabinet/INBOX/ and, for each file sitting there, runs
 * sanitizeFile_ (see OcrValidation.gs) to validate/fix it before it lands in
 * Filing Cabinet/PROCESSING/OUTBOX/ — or PROCESSING/REVIEW/<issue>/ if it
 * can't be fixed. No dedup or archiving yet — see PLAN.md Milestone 2 for
 * what's still to come.
 *
 * sanitizeFile_ itself decides between a plain move (already-valid PDFs,
 * the common no-op case) and a sanitize-then-move (everything else), so a
 * file always ends up relocated out of INBOX exactly once per run.
 *
 * The file list is snapshotted into a plain array up front, before any
 * processing starts — confirmed directly: iterating DriveApp's live
 * FileIterator while sanitizeFile_ moves/trashes files out of the same
 * folder mid-loop causes some files to be revisited (duplicate archiveOriginal_
 * copies, duplicate scratch docs, one file processed twice ~10-16s apart in a
 * single run). The iterator isn't a stable snapshot; mutating the folder
 * you're iterating over is the bug, not any Drive OCR/API flakiness.
 */

function monitorInbox() {
  var inboxId = getFolderId_('INBOX_FOLDER_ID');
  var runStart = new Date().getTime();

  var fileList = [];
  var iterator = DriveApp.getFolderById(inboxId).getFiles();
  while (iterator.hasNext()) {
    fileList.push(iterator.next());
  }

  var count = 0;
  for (var i = 0; i < fileList.length; i++) {
    var file = fileList[i];
    var fileName = file.getName();
    count++;
    var fileStart = new Date().getTime();
    sanitizeFile_(file);
    console.log('monitorInbox: file #' + count + ' (' + fileName + ') took '
      + (new Date().getTime() - fileStart) + 'ms; ' + (new Date().getTime() - runStart)
      + 'ms elapsed in this run so far');
  }
  console.log('monitorInbox: processed ' + count + ' file(s) in '
    + (new Date().getTime() - runStart) + 'ms total');
}

/**
 * One-time setup: run manually from the Apps Script editor to register the
 * time-driven trigger. Idempotent — clears any existing monitorInbox
 * trigger first so re-running this doesn't create duplicates.
 *
 * Apps Script has no native "file added to this Drive folder" event trigger
 * (unlike onEdit/onFormSubmit for Sheets/Forms) — this polls every minute
 * instead, the tightest interval ScriptApp.everyMinutes() allows (valid
 * values are 1, 5, 10, 15, 30). A true push-based alternative (Drive
 * watch()/webhooks) would need a Web App deployment, request verification,
 * and channel-renewal logic — a much bigger piece of infrastructure than
 * this project needs right now; see DESIGN.md.
 */
function installTrigger() {
  ScriptApp.getProjectTriggers().forEach(function (trigger) {
    if (trigger.getHandlerFunction() === 'monitorInbox') {
      ScriptApp.deleteTrigger(trigger);
    }
  });
  ScriptApp.newTrigger('monitorInbox').timeBased().everyMinutes(1).create();
}
