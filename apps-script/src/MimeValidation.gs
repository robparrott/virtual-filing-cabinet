/**
 * State PENDING_TRIAGE -> MIME_VALIDATED (see DESIGN.md's state table).
 * This only checks whether a file's MIME type is one this pipeline knows
 * how to handle at all — it does NOT check PDF validity, embedded images,
 * or extractable text; those are separate, not-yet-built states
 * (PDF_FORMATTED, TEXT_VERIFIED).
 *
 * MimeType.MICROSOFT_WORD was confirmed against the official Apps Script
 * MimeType enum reference (not assumed) to be the modern .docx MIME type
 * (application/vnd.openxmlformats-officedocument.wordprocessingml.document)
 * — the legacy .doc type is the separate MimeType.MICROSOFT_WORD_LEGACY.
 */
var SUPPORTED_MIME_TYPES_ = [
  MimeType.PDF,
  MimeType.MICROSOFT_WORD,
  MimeType.HTML
];

function validateMimeType_(file) {
  try {
    var mimeType = file.getMimeType();
    if (SUPPORTED_MIME_TYPES_.indexOf(mimeType) === -1) {
      reviewRoute_(file, 'CORRUPT_FILE', 'Unsupported MIME type: ' + mimeType);
      return null; // diverted — runChain_ stops here for this file
    }
    var mimeValidated = DriveApp.getFolderById(getFolderId_('PROCESSING_MIME_VALIDATED_FOLDER_ID'));
    file.moveTo(mimeValidated);
    return file;
  } catch (e) {
    reviewRoute_(file, 'CORRUPT_FILE', 'Exception during MIME validation: ' + e);
    return null;
  }
}
