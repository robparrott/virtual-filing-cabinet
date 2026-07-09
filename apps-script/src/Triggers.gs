/**
 * One-time setup: run manually from the Apps Script editor to register the
 * time-driven trigger (Apps Script requires this be done interactively for
 * auth the first time). Idempotent — clears any existing processInbox
 * trigger first so re-running this doesn't create duplicates.
 *
 * Registers exactly one trigger, for processInbox (see Pipeline.gs). Future
 * pipeline steps are added as chained function calls inside processInbox's
 * own logic (runChain_), not as additional triggers — so this stays a single
 * one-time step even as the pipeline grows past state 1→2.
 *
 * Apps Script has no native "file added to this Drive folder" event trigger
 * (unlike onEdit/onFormSubmit for Sheets/Forms) — this polls every minute
 * instead, the tightest interval ScriptApp.everyMinutes() allows (valid
 * values are 1, 5, 10, 15, 30). A true push-based alternative (Drive
 * watch()/webhooks) would need a Web App deployment, request verification,
 * and channel-renewal logic — a much bigger piece of infrastructure than
 * this project needs right now; see DESIGN.md.
 */
function installTriggers() {
  ScriptApp.getProjectTriggers().forEach(function (trigger) {
    if (trigger.getHandlerFunction() === 'processInbox') {
      ScriptApp.deleteTrigger(trigger);
    }
  });
  ScriptApp.newTrigger('processInbox').timeBased().everyMinutes(1).create();
}
