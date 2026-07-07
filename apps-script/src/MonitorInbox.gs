/**
 * First, deliberately minimal step of the deterministic pipeline: watch
 * Filing Cabinet/INBOX/ and relocate whatever's sitting there into
 * Filing Cabinet/PROCESSING/OUTBOX/. No validation, dedup, or archiving yet
 * — see PLAN.md Milestone 2 for what's still to come.
 *
 * "Copy to OUTBOX" is implemented here as a move (the file's parent folder
 * changes; no duplicate is created) rather than a true Drive copy, so a file
 * ends up in exactly one place and re-running this doesn't pile up repeats.
 * If literal duplication is actually wanted instead, swap moveTo() below for
 * file.makeCopy(DriveApp.getFolderById(outboxId)).
 */

function monitorInbox() {
  var inboxId = getFolderId_('INBOX_FOLDER_ID');
  var outboxId = getFolderId_('OUTBOX_FOLDER_ID');
  var outbox = DriveApp.getFolderById(outboxId);

  var files = DriveApp.getFolderById(inboxId).getFiles();
  while (files.hasNext()) {
    var file = files.next();
    file.moveTo(outbox);
    console.log('Moved to OUTBOX: ' + file.getName());
  }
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
