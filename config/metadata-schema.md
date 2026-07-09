# YAML Metadata Schema

While a document is being processed, a matching `.yaml` file (same basename, `.yaml` extension) travels with it through `PROCESSING/` and is updated in place as fields become known. This is a flat key/value structure — no nested YAML features are used, so a minimal hand-rolled reader/writer is enough, no library needed.

**`ARCHIVE/` never gets this file.** It holds only the untouched original — no dates, no sidecars, nothing added. Where this metadata is persisted once a document is filed into `CABINET/` (so it survives after the transient `PROCESSING/` copy is gone) is an open detail for a later milestone to decide — not fixed yet.

## Fields

| Field | Written by | Description |
|---|---|---|
| `content_hash` | `Dedup.gs` / `MetadataExtractor.gs` | `sha256:...` of the normalized extracted text — the idempotency key |
| `source` | `MetadataExtractor.gs` | `scanner` \| `gmail` \| `manual` \| `backfill` |
| `original_filename` | `MetadataExtractor.gs` | The filename as it arrived in `INBOX/` |
| `ingested_at` | `MetadataExtractor.gs` | ISO 8601 timestamp |
| `ocr_method` | states 3-4 (`MIME_VALIDATED`/`PDF_FORMATTED`, not yet built — see DESIGN.md) | `embedded` \| `drive-ocr` \| `none` |
| `text_layer_present` | states 3-4 (not yet built) | boolean |
| `format_converted` | states 3-4 (not yet built) | boolean — true if the source wasn't already a PDF (Word doc, HTML, image) and was auto-converted |
| `category` | `GeminiClassifier.gs` | Must match `config/taxonomy.json` |
| `subcategory` | `GeminiClassifier.gs` | Optional; must match taxonomy if present |
| `person_object` | `GeminiClassifier.gs` | Must match `config/taxonomy.json` |
| `year` | `GeminiClassifier.gs` | 4-digit year |
| `document_date` | `GeminiClassifier.gs` | Optional, best-effort only — see naming-convention.md |
| `short_description` | `GeminiClassifier.gs` | Source for the filename's title portion |
| `classification_confidence` | `GeminiClassifier.gs` | 0.0–1.0 |
| `filed_path` | `ReconcileCabinet.gs` | Full path once a human moves the file into `CABINET/` |
| `filed_at` | `ReconcileCabinet.gs` | ISO 8601 timestamp, set alongside `filed_path` |

## Design intent

This schema is deliberately minimal but structured, so that a future agent could eventually answer questions about fiscal state, bills, insurance, or property by scanning recorded metadata rather than re-OCRing any PDF. Keep new fields flat, scalar, and consistently named if the schema grows.

## Example

```yaml
content_hash: sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08
source: scanner
original_filename: img_00234.pdf
ingested_at: 2026-07-02T14:00:00Z
ocr_method: embedded
text_layer_present: true
category: Tax
subcategory: 1099s
person_object: <FAMILY_MEMBER_1>
year: 2025
document_date: 2025-03-14
short_description: Brokerage 1099 DIV
classification_confidence: 0.92
filed_path: Filing Cabinet/CABINET/Tax/2025/<FAMILY_MEMBER_1>/2025-03-14_Brokerage_1099_DIV.pdf
filed_at: 2026-07-05T09:00:00Z
```
