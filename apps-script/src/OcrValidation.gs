/**
 * Sanitization step: for each file leaving INBOX/, confirm it's a searchable
 * PDF before it lands in PROCESSING/OUTBOX/. Anything that can't be safely
 * confirmed goes to the matching PROCESSING/REVIEW/<issue-class>/ folder
 * instead of a best guess — see DESIGN.md's Full Pipeline section.
 *
 * No OCR fallback for image content (deliberate, current limitation): Drive's
 * PDF/image-to-Doc conversion recognizes text from embedded images regardless
 * of the `ocr` flag (confirmed directly — see extractText_), so "real text
 * found" can't be trusted to mean "this file already has its own text layer"
 * once an image is involved. Auto-"fixing" it by exporting the OCR'd Doc back
 * to PDF was tried and rejected: rendering both versions side by side showed
 * Drive's export visibly alters the page (image resized/repositioned,
 * recognized text appended below it as separate flowing content) rather than
 * adding an invisible text layer over the original scan — not an acceptable
 * silent transformation. So for now: any PDF/image containing an embedded
 * image goes to REVIEW/no-text-layer/ for a human to handle, full stop, even
 * if Drive's conversion found text. Only PDFs with no embedded image (and
 * therefore an unambiguous text-layer check) or non-image convertible
 * sources (Word doc, HTML) get auto-processed.
 *
 * Every file is also archived, unconditionally, before anything else happens
 * to it: the untouched original always gets a copy in ARCHIVE/ORIGINAL/,
 * regardless of whether sanitization succeeds — per CLAUDE.md's core
 * architecture rule, a document not sitting in ARCHIVE/ is a bug, not
 * something to work around. Whenever a file is confirmed to be a valid,
 * searchable PDF, that PDF also gets a copy in ARCHIVE/PDFs/. Dedup.gs
 * doesn't exist yet, so this doesn't check for or skip duplicates — that's
 * still a future milestone (see PLAN.md).
 */

// A raw character-count threshold isn't enough: Drive's converters decode
// non-text/corrupt input leniently, producing plenty of *characters*
// (mojibake, replacement characters) without any real *words*. Require a
// minimum number of actual alphabetic word-like tokens instead. Calibrated
// against a real fixture (43 four-letter+ words in a short receipt) vs.
// random-byte garbage decoded the same way (at most 1) — 4 letters/5 words
// gives a wide safety margin either direction.
var MIN_WORD_COUNT_ = 5;
var WORD_PATTERN_ = /[A-Za-z]{4,}/g;

function hasRealText_(text) {
  var matches = text.match(WORD_PATTERN_);
  return !!matches && matches.length >= MIN_WORD_COUNT_;
}

function sanitizeFile_(file) {
  var outbox = DriveApp.getFolderById(getFolderId_('OUTBOX_FOLDER_ID'));
  var mimeType = file.getMimeType();

  try {
    archiveOriginal_(file);
    if (mimeType === MimeType.PDF) {
      sanitizePdf_(file, outbox);
    } else if (isConvertibleToDoc_(mimeType)) {
      sanitizeConvertible_(file, outbox, mimeType.indexOf('image/') === 0);
    } else {
      reviewRoute_(file, 'corrupt-file', 'Unsupported mime type: ' + mimeType);
    }
  } catch (e) {
    reviewRoute_(file, 'corrupt-file', 'Exception during sanitization: ' + e);
  }
}

// Unconditional: every file, regardless of what happens to it next, gets an
// untouched copy in ARCHIVE/ORIGINAL/ — see the header comment above.
function archiveOriginal_(file) {
  var archiveOriginal = DriveApp.getFolderById(getFolderId_('ARCHIVE_ORIGINAL_FOLDER_ID'));
  file.makeCopy(file.getName(), archiveOriginal);
}

// Only called once a file is confirmed to be a valid, searchable PDF — see
// the header comment above.
function archiveSanitizedPdf_(blob, name) {
  var archivePdfs = DriveApp.getFolderById(getFolderId_('ARCHIVE_PDFS_FOLDER_ID'));
  archivePdfs.createFile(blob).setName(name);
}

function isConvertibleToDoc_(mimeType) {
  return mimeType === MimeType.MICROSOFT_WORD
    || mimeType === 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
    || mimeType === MimeType.HTML
    || mimeType.indexOf('image/') === 0;
}

// Matches a PDF image XObject's dictionary declaration (/Subtype /Image or
// /Subtype/Image) — this appears in cleartext even when the image's own
// pixel data is FlateDecode-compressed, since it's the object dictionary
// key, not stream content. Confirmed directly against all four PDF/DOCX
// fixtures: correctly absent for a pure-text PDF and a Word doc, present for
// both image-based PDFs. A looser plain "/Image" substring search produced a
// false positive on the pure-text fixture (a coincidental match, likely
// inside compressed stream bytes), so this more specific pattern is used
// instead.
var IMAGE_SUBTYPE_PATTERN_ = /\/Subtype\s*\/Image/;

function hasEmbeddedImage_(file) {
  var raw = file.getBlob().getDataAsString('ISO-8859-1');
  return IMAGE_SUBTYPE_PATTERN_.test(raw);
}

function sanitizePdf_(file, outbox) {
  var basename = stripExtension_(file.getName());
  var hasImage = hasEmbeddedImage_(file);
  var attempt = extractText_(file);

  if (hasRealText_(attempt.text) && !hasImage) {
    trashScratchDoc_(attempt.docId);
    archiveSanitizedPdf_(file.getBlob(), basename + '.pdf');
    file.moveTo(outbox);
    console.log('Already a searchable PDF, moved unchanged: ' + file.getName());
    return;
  }

  trashScratchDoc_(attempt.docId);
  if (hasImage) {
    reviewRoute_(file, 'no-text-layer',
      'PDF contains an embedded image — auto-sanitizing via OCR would visibly alter the ' +
      'page (confirmed: resizes/repositions the image, appends recognized text below it) ' +
      'rather than adding an invisible text layer over the original; needs human review for now');
  } else {
    reviewRoute_(file, 'no-text-layer', 'No usable embedded text found');
  }
}

function sanitizeConvertible_(file, outbox, isImage) {
  var basename = stripExtension_(file.getName());

  if (isImage) {
    // Same reasoning as sanitizePdf_'s image case: OCR-ing a raw image and
    // exporting the result would visibly alter it rather than add an
    // invisible text layer. Route to review without attempting conversion.
    reviewRoute_(file, 'no-text-layer',
      'Image file — auto-sanitizing via OCR would visibly alter it rather than add an ' +
      'invisible text layer over the original; needs human review for now');
    return;
  }

  var attempt = extractText_(file);
  if (!hasRealText_(attempt.text)) {
    trashScratchDoc_(attempt.docId);
    reviewRoute_(file, 'no-text-layer', 'No usable text after conversion');
    return;
  }

  var sanitizedBlob = DriveApp.getFileById(attempt.docId).getAs('application/pdf');
  trashScratchDoc_(attempt.docId);
  verifyExportedPdf_(sanitizedBlob, file.getName());
  archiveSanitizedPdf_(sanitizedBlob, basename + '.pdf');
  outbox.createFile(sanitizedBlob).setName(basename + '.pdf');
  file.setTrashed(true);
  console.log('Converted ' + file.getName() + ' -> ' + basename + '.pdf (archived to ARCHIVE/PDFs + placed in OUTBOX)');
}

function trashScratchDoc_(docId) {
  DriveApp.getFileById(docId).setTrashed(true);
}

/**
 * Diagnostic only, non-blocking: re-converts the just-exported sanitized PDF
 * blob back through a fresh Doc conversion and logs how much real text THAT
 * finds. This checks whether the exported PDF blob itself actually contains
 * searchable text, independent of what DocumentApp saw on the scratch Doc it
 * was exported from — these two have been confirmed to diverge for OCR'd
 * content (not currently reachable here since image/OCR paths route to
 * review before ever exporting, but kept as a safety net for the remaining
 * Word/HTML conversion path). Any failure here is only logged, never allowed
 * to change control flow.
 */
function verifyExportedPdf_(blob, label) {
  var tempFile;
  var copyId;
  try {
    tempFile = DriveApp.getRootFolder().createFile(blob);
    var resource = { title: label + ' (export-verify scratch)', mimeType: MimeType.GOOGLE_DOCS };
    var copy = Drive.Files.copy(resource, tempFile.getId(), {});
    copyId = copy.id;
    var text = DocumentApp.openById(copy.id).getBody().getText().trim();
    var words = (text.match(WORD_PATTERN_) || []).length;
    console.log('  [' + label + '] post-export verify: exported PDF itself re-converts to '
      + text.length + ' chars, ' + words + ' 4+ letter words');
  } catch (e) {
    console.log('  [' + label + '] post-export verify threw: ' + e);
  } finally {
    if (copyId) { DriveApp.getFileById(copyId).setTrashed(true); }
    if (tempFile) { tempFile.setTrashed(true); }
  }
}

/**
 * Converts a copy of `file` to a Google Doc (Advanced Drive Service) and
 * reads back its text via DocumentApp — the native, documented way to read a
 * Google Doc's text (confirmed against Google's Apps Script reference docs),
 * not a Blob format conversion. Two different Blob conversions were tried
 * for this and both failed on live testing: getAs('text/plain') throws "not
 * supported" deterministically (confirmed via the official Blob.getAs()
 * reference — not a valid conversion for a Google Doc in Apps Script's Blob
 * converter, despite the raw Drive REST export endpoint supporting
 * text/plain fine); getAs('text/markdown') — the one Blob conversion
 * Google's own docs *do* list as valid for a Doc source — threw "conversion
 * failed" on every attempt regardless. DocumentApp is Apps Script's own
 * native document model, not a conversion at all.
 *
 * No `ocr` flag: Drive's conversion recognizes text from embedded images
 * regardless of whether OCR is requested (confirmed directly — explicit
 * `ocr: false` behaved identically to omitting it, both still recognizing 26
 * words from a fixture verified via pypdf/pdfminer to have zero embedded
 * text). The flag likely only affects OCR language/quality, not on/off. See
 * hasEmbeddedImage_ in sanitizePdf_ for how image ambiguity is actually
 * handled (a structural check on the source file, not this flag) — since
 * that flag can't be trusted to control OCR at all, callers here never rely
 * on it, and image/OCR cases are routed to review before ever calling this.
 */
function extractText_(file) {
  var resource = { title: file.getName() + ' (sanitize scratch)', mimeType: MimeType.GOOGLE_DOCS };
  var copyStart = new Date().getTime();
  var copy = Drive.Files.copy(resource, file.getId(), {});
  console.log('extractText_(' + file.getName() + '): copy -> docId '
    + copy.id + ' (copy() took ' + (new Date().getTime() - copyStart) + 'ms)');
  var text = readTextWithRetry_(copy.id, file.getName());
  return { text: text, docId: copy.id };
}

// Retries on both an exception and on insufficient text — a freshly copied
// Doc isn't always immediately readable. Kept as a general defensive measure
// against transient Drive hiccups now that OCR-specific timing isn't a
// concern for the paths that still call this (Word/HTML conversion, and the
// no-image PDF text-layer check).
function readTextWithRetry_(docId, label) {
  var maxAttempts = 5;
  var delayMs = 1500;
  var text = '';
  for (var i = 0; i < maxAttempts; i++) {
    var attemptStart = new Date().getTime();
    try {
      text = DocumentApp.openById(docId).getBody().getText().trim();
      var words = (text.match(WORD_PATTERN_) || []).length;
      console.log('  [' + label + '] attempt ' + (i + 1) + '/' + maxAttempts + ': '
        + text.length + ' chars, ' + words + ' 4+ letter words ('
        + (new Date().getTime() - attemptStart) + 'ms)');
      if (hasRealText_(text)) {
        return text;
      }
    } catch (e) {
      console.log('  [' + label + '] attempt ' + (i + 1) + '/' + maxAttempts + ': threw ' + e
        + ' (' + (new Date().getTime() - attemptStart) + 'ms)');
      text = '';
    }
    if (i < maxAttempts - 1) {
      Utilities.sleep(delayMs);
    }
  }
  return text;
}

var REVIEW_FOLDER_PROPERTY_ = {
  'no-text-layer': 'REVIEW_NO_TEXT_LAYER_FOLDER_ID',
  'corrupt-file': 'REVIEW_CORRUPT_FILE_FOLDER_ID'
};

function reviewRoute_(file, issueClass, reason) {
  var folder = DriveApp.getFolderById(getFolderId_(REVIEW_FOLDER_PROPERTY_[issueClass]));
  file.moveTo(folder);
  console.log('Routed to REVIEW/' + issueClass + '/: ' + file.getName() + ' (' + reason + ')');
}

function stripExtension_(name) {
  var lastDot = name.lastIndexOf('.');
  return lastDot > 0 ? name.substring(0, lastDot) : name;
}
