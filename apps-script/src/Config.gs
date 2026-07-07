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
