/**
 * Sole access point for Script Properties (folder IDs, secrets). No other
 * file should call PropertiesService directly — see CLAUDE.md.
 */

function getFolderId_(key) {
  var value = PropertiesService.getScriptProperties().getProperty(key);
  if (!value) {
    throw new Error('Missing required Script Property: ' + key + '. See docs/setup-checklist.md.');
  }
  return value;
}

// Callable via `clasp run setScriptProperties_ --params '[{"KEY": "value", ...}]'`
// — see docs/gcp-automation-bootstrap.md. Requires the Apps Script project's
// executionApi manifest access + a one-time GCP-project link before clasp
// run works at all; see that doc for the full prerequisite chain.
function setScriptProperties_(props) {
  PropertiesService.getScriptProperties().setProperties(props, true);
}
