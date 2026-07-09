/**
 * State PDF_FORMATTED -> TEXT_VERIFIED (OUTBOX/) — see DESIGN.md's state
 * table. This is the last link in the happy path; it replaces the
 * moveToOutbox_ stub entirely (deleted, see Outbox.gs's former header
 * comment / PLAN.md).
 *
 * Detects embedded-image content the same way OcrValidation.gs (retired)
 * did, but via a cleaner mechanism: convert the PDF to a scratch Google Doc
 * (Drive.Files.copy(..., {convert: true}), the same technique PdfFormat.gs
 * uses) and inspect the RESULTING DOC'S STRUCTURE. **Confirmed directly
 * this session (live test failure, then verified against official Apps
 * Script docs) that Body.getImages() alone is NOT enough**: it only
 * returns INLINE images, but Drive's PDF-to-Doc conversion places a
 * scanned page's image as a POSITIONED (floating/anchored) image instead —
 * a genuinely different element type that getImages() cannot see at all.
 * bodyHasAnyImage_() below checks both. Any embedded image -> ALWAYS
 * routes to REVIEW/NO_TEXT_LAYER, never auto-OCR'd, regardless of whether
 * Drive's conversion also recognized text (confirmed this session: Drive
 * recognizes text from images regardless of the `ocr` flag, so "found
 * text" cannot be trusted to mean "already has a real text layer" once an
 * image is involved).
 *
 * Strips PdfFormat.gs's transient "<hash>__" filename prefix FIRST, before
 * any check — confirmed directly this session (a live test run) that
 * leaving it in place until the OUTBOX success path, as before, meant a
 * file diverted to REVIEW/NO_TEXT_LAYER or REVIEW/CORRUPT_FILE still
 * showed the hash-gibberish-prefixed name to the human reviewing it there.
 *
 * Non-empty text still isn't sufficient on its own to trust: confirmed
 * directly this session that Drive's HTML-to-Doc conversion is lenient
 * enough to decode purely garbage bytes (an .html file that's really
 * corrupted binary data) into some non-empty text without ever throwing.
 * looksLikeRealText_() below rejects text that's mostly not recognizable
 * words, routing it to REVIEW/CORRUPT_FILE instead of trusting it.
 *
 * Known, deliberately accepted gap (not fixed here): a pure-image PDF with
 * NO pre-existing text layer can still bypass REVIEW/NO_TEXT_LAYER, because
 * Drive's own conversion silently full-OCRs the image and discards it
 * entirely — leaving no image element for bodyHasAnyImage_ to catch, and no
 * API-level way to distinguish "Drive's OCR guess" from a genuine text
 * layer. Deferred by design to the future metadata-extraction stage (state
 * 6, see PLAN.md), which is expected to address it by keeping the
 * non-authoritative PDF as-is and recording any extracted text in a
 * separate sidecar that references the original, rather than trusting it
 * silently here.
 */
function verifyTextLayer_(file) {
  var scratchDocId = null;
  var parsed = splitHashPrefix_(file.getName());
  file.setName(parsed.name);
  try {
    var converted = Drive.Files.copy({ title: 'scratch-verify-' + file.getId() }, file.getId(), { convert: true });
    scratchDocId = converted.id;
    var body = DocumentApp.openById(scratchDocId).getBody();
    var hasImage = bodyHasAnyImage_(body);
    var text = body.getText();

    DriveApp.getFileById(scratchDocId).setTrashed(true);
    scratchDocId = null;

    if (hasImage) {
      reviewRoute_(file, 'NO_TEXT_LAYER', 'Embedded image detected — never auto-OCR\'d, see DESIGN.md');
      return null;
    }
    if (text.trim().length === 0) {
      reviewRoute_(file, 'NO_TEXT_LAYER', 'No usable extractable text');
      return null;
    }
    if (!looksLikeRealText_(text)) {
      reviewRoute_(file, 'CORRUPT_FILE', 'Extracted text failed real-word sanity check — likely corrupted/garbled content');
      return null;
    }

    archivePdfIfNew_(file, parsed.hash);

    var outbox = DriveApp.getFolderById(getFolderId_('OUTBOX_FOLDER_ID'));
    file.moveTo(outbox);
    return file;
  } catch (e) {
    if (scratchDocId) {
      try { DriveApp.getFileById(scratchDocId).setTrashed(true); } catch (cleanupError) { /* best effort */ }
    }
    reviewRoute_(file, 'CORRUPT_FILE', 'Exception during text verification: ' + e);
    return null; // diverted — runChain_ stops here for this file
  }
}

// bodyHasAnyImage_ BODY — true if the document body contains an image of
// either kind Google Docs distinguishes: an inline image (embedded in the
// text flow) or a positioned image (anchored to a paragraph but floating/
// absolutely placed — confirmed against the official Apps Script
// Paragraph reference as the type Drive's PDF-to-Doc conversion actually
// uses for a scanned page's image).
function bodyHasAnyImage_(body) {
  if ((body.getImages() || []).length > 0) {
    return true;
  }
  var paragraphs = body.getParagraphs() || [];
  for (var i = 0; i < paragraphs.length; i++) {
    if (paragraphs[i].getPositionedImages().length > 0) {
      return true;
    }
  }
  return false;
}

// looksLikeRealText_ TEXT — true if TEXT is mostly recognizable words rather
// than garbled/binary-decoded noise. Confirmed directly this session (a live
// test) that Drive's HTML-to-Doc conversion is lenient enough to decode pure
// garbage bytes (uploaded with an .html extension) into some non-empty text
// without ever throwing, so the emptiness check above isn't enough to catch
// corrupted HTML content — verified this threshold against real fixture
// output before using it: the corrupted fixture's extracted text scores
// ~0.03, every legitimate fixture (including ones dense with model/serial
// numbers and dollar amounts) scores >= 0.87.
function looksLikeRealText_(text) {
  var words = text.split(/\s+/).filter(function (w) { return w.length > 0; });
  if (words.length < 3) { return false; }
  var wordlike = words.filter(function (w) { return /^[A-Za-z0-9.,$#:'-]+$/.test(w); });
  return (wordlike.length / words.length) >= 0.6;
}

/**
 * Mirrors archiveOriginalIfNew_ (Triage.gs) but for the final, validated PDF
 * rather than the raw original — content-hash deduped so re-verifying
 * identical content doesn't pile up duplicate ARCHIVE/PDFS/ copies. Does
 * not gate the pipeline, same as the ORIGINAL/ dedup. Takes the hash as a
 * parameter (the pre-conversion hash PdfFormat.gs carried through via the
 * filename) rather than computing it from `file`'s current bytes — see
 * PdfFormat.gs's header comment for why re-hashing the final PDF bytes
 * here would be unreliable.
 */
function archivePdfIfNew_(file, hash) {
  var archivePdfsId = getFolderId_('ARCHIVE_PDFS_FOLDER_ID');
  if (findByHashPrefix_(archivePdfsId, hash)) {
    console.log('archivePdfIfNew_: ' + file.getName() + ' already archived (hash '
      + hash + '), skipping duplicate copy');
    return;
  }
  DriveApp.getFolderById(archivePdfsId).createFile(file.getBlob()).setName(withHashPrefix_(hash, file.getName()));
}
