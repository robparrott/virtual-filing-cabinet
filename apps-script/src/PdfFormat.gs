/**
 * State MIME_VALIDATED -> PDF_FORMATTED (see DESIGN.md's state table). Gets
 * every file into a real PDF container:
 *   - Already MimeType.PDF -> passthrough (no-op move; the common case for
 *     born-digital PDFs).
 *   - MimeType.MICROSOFT_WORD (.docx) or MimeType.HTML -> converted via the
 *     Advanced Drive Service (v2): Drive.Files.copy(..., {convert: true})
 *     turns the upload into a native Google Doc, then Blob.getAs('application/pdf')
 *     exports that Doc as a real PDF (confirmed against the official Apps
 *     Script Blob reference: 'application/pdf' is documented as the one
 *     universally-valid getAs() target). The intermediate Google Doc copy
 *     and the original non-PDF file are both trashed afterward — the
 *     original is safe to discard here since an untouched copy already
 *     lives permanently in ARCHIVE/ORIGINAL/ from PENDING_TRIAGE.
 *
 * This does NOT check whether the resulting PDF has an embedded image or
 * usable extractable text — that's state 5 (TEXT_VERIFIED); see
 * TextVerification.gs's verifyTextLayer_().
 *
 * Carries a hash of the file's PRE-conversion bytes forward as a transient
 * "<hash>__<name>" filename prefix (see Utils.gs's withHashPrefix_) — this
 * is the SAME deterministic hash archiveOriginalIfNew_ already computed,
 * captured here before any conversion happens (identical for a PDF
 * passthrough too, since nothing has touched the bytes yet). Confirmed
 * directly this session that this is necessary, not just tidy: PDF export
 * from a converted Google Doc is NOT byte-deterministic, so re-hashing the
 * FINAL PDF bytes at state 5 fails to dedup two uploads of identical
 * source content (a real bug this fixes) — TextVerification.gs's
 * verifyTextLayer_() extracts this hash and strips the prefix back off
 * before the file becomes visible in OUTBOX/.
 */
function formatAsPdf_(file) {
  try {
    var pdfFormatted = DriveApp.getFolderById(getFolderId_('PROCESSING_PDF_FORMATTED_FOLDER_ID'));
    var hash = sha256Hex_(file.getBlob().getBytes());

    if (file.getMimeType() === MimeType.PDF) {
      file.setName(withHashPrefix_(hash, file.getName()));
      file.moveTo(pdfFormatted);
      return file;
    }

    var baseName = stripExtension_(file.getName());
    var converted = Drive.Files.copy({ title: baseName }, file.getId(), { convert: true });
    var convertedDoc = DriveApp.getFileById(converted.id);
    var pdfBlob = convertedDoc.getAs('application/pdf').setName(withHashPrefix_(hash, baseName + '.pdf'));
    var pdfFile = pdfFormatted.createFile(pdfBlob);

    convertedDoc.setTrashed(true); // intermediate Google Doc copy, scratch only
    file.setTrashed(true); // original non-PDF working copy — permanent copy already in ARCHIVE/ORIGINAL/

    return pdfFile;
  } catch (e) {
    reviewRoute_(file, 'CORRUPT_FILE', 'Exception during PDF formatting: ' + e);
    return null; // diverted — runChain_ stops here for this file
  }
}
