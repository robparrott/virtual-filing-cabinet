/**
 * Shared, stage-agnostic helpers reused by every pipeline transformation.
 * No business/transformation logic lives here — just the mechanics every
 * transformation needs: listing a folder safely, routing to the dead-letter
 * REVIEW/<REASON>/ queue, and content-hashing for ARCHIVE/ORIGINAL/ and
 * ARCHIVE/PDFS/ dedup (see Triage.gs's archiveOriginalIfNew_ and
 * TextVerification.gs's archivePdfIfNew_).
 */

// snapshotFolder_ FOLDER_PROPERTY_KEY — lists a folder's files into a plain
// array up front. Never iterate a live FileIterator while moving files out
// of that same folder mid-loop — confirmed directly this session that doing
// so causes files to be revisited (the iterator isn't a stable snapshot).
//
// Skips a file literally named "README.md": bin/deploy.sh uploads one into
// every managed folder (including INBOX/) as human-facing documentation,
// not content to process — confirmed directly this session that without
// this guard, processInbox() swept the INBOX/ README into the pipeline
// like any other file the moment a trigger fired.
function snapshotFolder_(folderPropertyKey) {
  var folderId = getFolderId_(folderPropertyKey);
  var iterator = DriveApp.getFolderById(folderId).getFiles();
  var files = [];
  while (iterator.hasNext()) {
    var file = iterator.next();
    if (file.getName() === 'README.md') { continue; }
    files.push(file);
  }
  return files;
}

// The dead-letter queue: every unhappy ending, from any transformation,
// lands in one of these REVIEW/<REASON>/ subfolders with a specific reason —
// never silently dropped or guessed at.
var REVIEW_FOLDER_PROPERTY_ = {
  'NO_TEXT_LAYER': 'REVIEW_NO_TEXT_LAYER_FOLDER_ID',
  'CORRUPT_FILE': 'REVIEW_CORRUPT_FILE_FOLDER_ID'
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

// sha256Hex_ BYTES — hex-encoded SHA-256 digest, used as the content-based
// idempotency key for ARCHIVE/ORIGINAL/ dedup (see DESIGN.md's Idempotency
// section — this is the first slice of that, just the hash + skip-if-
// duplicate part, not the fuller new/ignore/self-heal branching).
function sha256Hex_(bytes) {
  var digest = Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, bytes);
  return digest.map(function (b) {
    return ('0' + (b & 0xFF).toString(16)).slice(-2);
  }).join('');
}

// withHashPrefix_ / splitHashPrefix_ — the shared "<hash>__<name>" naming
// convention used everywhere a hash needs to travel with a file (ARCHIVE/
// filenames, and the transient PDF_FORMATTED naming PdfFormat.gs uses to
// carry the pre-conversion hash through to TextVerification.gs — see that
// file's header comment for why the hash can't just be recomputed from the
// final PDF's bytes).
var HASH_PREFIX_SEPARATOR_ = '__';

function withHashPrefix_(hash, name) {
  return hash + HASH_PREFIX_SEPARATOR_ + name;
}

function splitHashPrefix_(name) {
  var idx = name.indexOf(HASH_PREFIX_SEPARATOR_);
  if (idx === -1) { return { hash: null, name: name }; }
  return { hash: name.substring(0, idx), name: name.substring(idx + HASH_PREFIX_SEPARATOR_.length) };
}

// findByHashPrefix_ FOLDER_ID HASH — true if a file whose name contains HASH
// already exists directly under FOLDER_ID. Uses the Advanced Drive Service
// (v2) since DriveApp itself only supports exact-name lookup, not substring
// search. v2's field names were confirmed empirically (not assumed) to
// differ from v3: `items` not `files`, `title` not `name`, `maxResults` not
// `pageSize`.
function findByHashPrefix_(folderId, hash) {
  var query = "'" + folderId + "' in parents and title contains '" + hash + "' and trashed=false";
  var response = Drive.Files.list({ q: query, maxResults: 1, fields: 'items(id)' });
  return !!(response.items && response.items.length > 0);
}
