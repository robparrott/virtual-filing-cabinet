# File Naming Convention

Every document filed into `Filing Cabinet/CABINET/` (the categorized, human-browsable view) is renamed to:

```
YYYY-MM-DD_Appropriate_Title....ext
```

- **`YYYY-MM-DD`** — ISO date prefix. Use the document's actual date (e.g. a statement or invoice date) only if it is trivially extractable from OCR text with confidence. Otherwise, fall back to the ingestion date. Do not build dedicated date-extraction logic beyond what the classifier can pull out incidentally — see [DESIGN.md](../DESIGN.md) for the full rationale.
- **`Appropriate_Title`** — an underscore-joined, human-readable descriptive title, sourced directly from the classifier's `short_description` field (spaces converted to underscores).
- **`.ext`** — the original file extension, preserved as-is.

Example: `2025-03-14_Brokerage_1099_DIV.pdf`

Files in `Filing Cabinet/ARCHIVE/` are never renamed — they are kept "as-is" (original filename and bytes) as the permanent, immutable source of truth. Only the derived `CABINET/` copy follows this naming convention.
