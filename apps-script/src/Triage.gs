/**
 * The first, and currently only, pipeline transformation. The only function
 * that reads from INBOX/ — every later transformation (not yet built) reads
 * from its own PROCESSING/<STATE>/ subfolder instead. See DESIGN.md's state
 * table and Pipeline.gs's runChain_ for how this fits into the whole chain.
 *
 * Atomic, stateless, single-input-directory, always-moves — per the
 * functional-pipeline principles in DESIGN.md: claims the file (moves it out
 * of INBOX/) FIRST, then does the slower archive-copy work SECOND. That
 * ordering, combined with processInbox() holding the script lock for its
 * entire run (see Pipeline.gs), is what prevents the file from ever being
 * visible to two overlapping executions at once.
 */
function copyToPendingTriage_(file) {
  try {
    var pendingTriage = DriveApp.getFolderById(getFolderId_('PROCESSING_PENDING_TRIAGE_FOLDER_ID'));
    file.moveTo(pendingTriage);   // claim, first
    archiveOriginalIfNew_(file);  // work, second — checksum-deduped
    return file;
  } catch (e) {
    reviewRoute_(file, 'CORRUPT_FILE', 'Exception during copy-to-pending-triage: ' + e);
    return null; // diverted — runChain_ stops here for this file
  }
}

// Archives an untouched copy of `file` into ARCHIVE/ORIGINAL/, unless a file
// with identical content (by SHA-256) is already archived there — in which
// case the archive copy is skipped, but the caller's pipeline continues
// regardless (this only prevents redundant ARCHIVE/ORIGINAL/ copies, it
// never gates or stops processing of the current file).
function archiveOriginalIfNew_(file) {
  var hash = sha256Hex_(file.getBlob().getBytes());
  var archiveOriginalId = getFolderId_('ARCHIVE_ORIGINAL_FOLDER_ID');

  if (findByHashPrefix_(archiveOriginalId, hash)) {
    console.log('archiveOriginalIfNew_: ' + file.getName() + ' already archived (hash '
      + hash + '), skipping duplicate copy');
    return;
  }

  DriveApp.getFolderById(archiveOriginalId).createFile(file.getBlob()).setName(withHashPrefix_(hash, file.getName()));
}
