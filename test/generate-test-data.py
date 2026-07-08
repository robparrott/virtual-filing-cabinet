#!/usr/bin/env python3
"""
Generates synthetic test fixtures into test/data/ — fake kitchen-appliance
receipts, entirely made up (fictional stores, brands, model/serial numbers).
No real people, institutions, or PII — see CLAUDE.md Sensitive Data Boundary.

Produces four "well-formed" documents plus a corrupted variant of each
(truncated + garbage tail, to test validation/robustness), plus one bonus
fixture with no corrupted variant:
  1. receipt-textual.pdf       - a fully text-based PDF (real, extractable text)
  2. receipt-word.docx         - a Word document
  3. receipt-scanned.pdf       - looks like a scanned image, with a simulated
                                  invisible OCR text layer (no real Tesseract
                                  run here — we already know the ground-truth
                                  text since we drew it, so the "OCR" layer is
                                  synthesized directly; good enough for a test
                                  fixture that needs to exercise "image PDF
                                  with an embedded text layer")
  4. receipt-email.html        - a self-contained HTML file simulating an
                                  emailed invoice
  5. receipt-scanned-no-ocr.pdf - looks like a scanned image, same as #3, but
                                  with NO text layer at all — for testing the
                                  "no embedded text -> Drive OCR fallback"
                                  path once that's built (no corrupt variant)

Requires: reportlab, python-docx, Pillow (see test/requirements.txt).
Run from a venv: pip install -r test/requirements.txt && python3 test/generate-test-data.py
"""

import os
import random

from PIL import Image, ImageDraw, ImageFont
from reportlab.lib.pagesizes import letter
from reportlab.pdfgen import canvas
from docx import Document

HERE = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = os.path.join(HERE, "data")
os.makedirs(DATA_DIR, exist_ok=True)


def path(name):
    return os.path.join(DATA_DIR, name)


# ---------------------------------------------------------------------------
# 1. Fully textual PDF — Kitchen Kingdom / Thermablend 9000 Stand Mixer
# ---------------------------------------------------------------------------
def make_textual_pdf():
    lines = [
        "KITCHEN KINGDOM",
        '"Where Every Meal Begins"',
        "123 Culinary Lane, Flavor Falls, ST 00000",
        "",
        "RECEIPT",
        "",
        "Order #: KK-208451",
        "Date: 2026-03-14",
        "Cashier: Priya",
        "",
        "Item                              Qty     Price",
        "------------------------------------------------",
        "Thermablend 9000 Stand Mixer        1    $249.99",
        "  Model: TBX-9000",
        "  Serial: TB9K-24-0417732",
        "  Color: Cobalt Blaze",
        "",
        "Extended Warranty (2yr)              1     $39.99",
        "------------------------------------------------",
        "Subtotal:                                 $289.98",
        "Sales Tax (7%):                            $20.30",
        "Total:                                    $310.28",
        "",
        "Payment: Visa ending 4417",
        "",
        "Thank you for shopping at Kitchen Kingdom!",
        "Returns accepted within 30 days with receipt.",
    ]
    c = canvas.Canvas(path("receipt-textual.pdf"), pagesize=letter)
    width, height = letter
    c.setFont("Courier", 11)
    y = height - 72
    for line in lines:
        c.drawString(72, y, line)
        y -= 15
    c.save()
    print("wrote", path("receipt-textual.pdf"))


# ---------------------------------------------------------------------------
# 2. Word doc — Appliance Ark / Frostbyte Deluxe Ice Cream Maker
# ---------------------------------------------------------------------------
def make_word_doc():
    doc = Document()
    doc.add_heading("APPLIANCE ARK", level=1)
    doc.add_paragraph('"Two of Every Gadget, One Great Deal"')
    doc.add_paragraph("88 Dockside Ave, Port Merriweather, ST 00001")
    doc.add_heading("SALES RECEIPT", level=2)

    doc.add_paragraph("Invoice #: AA-990214")
    doc.add_paragraph("Date: 2026-04-02")
    doc.add_paragraph("Sold To: Guest Customer")

    doc.add_paragraph("")
    doc.add_paragraph("Item: Frostbyte Deluxe Ice Cream Maker")
    doc.add_paragraph("Model: FB-450X")
    doc.add_paragraph("Serial Number: FBD450-77192-QK")
    doc.add_paragraph("Quantity: 1")
    doc.add_paragraph("Unit Price: $89.99")
    doc.add_paragraph("Accessories Bundle (2 spare paddles): $14.99")

    doc.add_paragraph("")
    doc.add_paragraph("Subtotal: $104.98")
    doc.add_paragraph("Tax (6.5%): $6.82")
    doc.add_paragraph("TOTAL: $111.80")

    doc.add_paragraph("")
    doc.add_paragraph("Payment Method: Debit Card")
    doc.add_paragraph("Thank you for choosing Appliance Ark.")
    doc.add_paragraph("All sales final on clearance items.")

    doc.save(path("receipt-word.docx"))
    print("wrote", path("receipt-word.docx"))


def render_receipt_image(lines, tmp_name):
    """Draws `lines` onto a plain white-ish image simulating a scanner/phone
    photo of a paper receipt. Returns (img_path, line_positions, img_w, img_h)
    where line_positions is [(text, pixel_y), ...] for an optional invisible
    text overlay."""
    img_w, img_h = 1000, 1400
    image = Image.new("RGB", (img_w, img_h), color=(250, 248, 240))
    draw = ImageDraw.Draw(image)
    try:
        font = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 24)
    except OSError:
        font = ImageFont.load_default()

    # A faint border + slight rotation-free "photo of paper" look
    draw.rectangle([20, 20, img_w - 20, img_h - 20], outline=(200, 200, 200), width=2)

    margin_x, y = 60, 60
    line_positions = []
    for line in lines:
        draw.text((margin_x, y), line, fill=(20, 20, 20), font=font)
        line_positions.append((line, y))
        y += 40

    img_path = path(tmp_name)
    image.save(img_path)
    return img_path, line_positions, img_w, img_h, margin_x


# ---------------------------------------------------------------------------
# 3. "Scanned" PDF — Gadget Galaxy / Toastmaster 4000 4-Slice Toaster
#    A raster image (simulating a phone/scanner photo of a receipt) with an
#    invisible text layer drawn at matching positions, simulating what a
#    scanner's OCR pass would embed.
# ---------------------------------------------------------------------------
def make_scanned_pdf():
    lines = [
        "GADGET GALAXY",
        '"Out of This World Deals"',
        "42 Orbit Circle, Meteor Heights, ST 00002",
        "",
        "RECEIPT #GG-3350871",
        "Date: 2026-01-22",
        "",
        "Toastmaster 4000 4-Slice Toaster",
        "Model: TM-4000S",
        "Serial: TM4K-2026-005589",
        "Price: $54.99   Qty: 1",
        "",
        "Subtotal: $54.99",
        "Tax: $3.85",
        "Total: $58.84",
        "",
        "Cash Tendered: $60.00",
        "Change: $1.16",
        "",
        "Thanks for visiting Gadget Galaxy!",
    ]

    img_path, line_positions, img_w, img_h, margin_x = render_receipt_image(
        lines, "_scanned_receipt_tmp.png"
    )

    # --- Build the PDF: full-page image + invisible text at matching spots ---
    pdf_path = path("receipt-scanned.pdf")
    page_w, page_h = letter
    c = canvas.Canvas(pdf_path, pagesize=letter)
    c.drawImage(img_path, 0, 0, width=page_w, height=page_h)

    # Map the image's pixel Y (top-down) to PDF points (bottom-up), scaling
    # image pixels -> PDF points using the same aspect mapping as drawImage.
    scale_y = page_h / img_h
    scale_x = page_w / img_w
    c.setFont("Helvetica", 10)
    c.setFillAlpha(0)  # invisible, but real text in the content stream
    for text, img_y in line_positions:
        if not text.strip():
            continue
        pdf_x = margin_x * scale_x
        pdf_y = page_h - (img_y + 24) * scale_y  # +24 to roughly baseline-align
        c.drawString(pdf_x, pdf_y, text)
    c.showPage()
    c.save()

    os.remove(img_path)
    print("wrote", pdf_path)


# ---------------------------------------------------------------------------
# 5 (bonus). "Scanned" PDF with NO OCR text layer — Countertop Cove /
#    Wafflemeister 3000 Belgian Waffle Iron. Same idea as #3 (an image
#    simulating a scan), but deliberately WITHOUT any invisible text overlay
#    — a genuine image-only PDF, nothing extractable. Useful for testing the
#    "no embedded text -> fall back to Drive's own OCR" path once that's built.
# ---------------------------------------------------------------------------
def make_scanned_no_ocr_pdf():
    lines = [
        "COUNTERTOP COVE",
        '"Every Kitchen\'s Best Friend"',
        "5 Griddle Way, Butterburg, ST 00004",
        "",
        "RECEIPT #CC-661204",
        "Date: 2026-02-09",
        "",
        "Wafflemeister 3000 Belgian Waffle Iron",
        "Model: WM-3000B",
        "Serial: WM3K-2026-884471",
        "Price: $64.99   Qty: 1",
        "",
        "Subtotal: $64.99",
        "Tax: $4.55",
        "Total: $69.54",
        "",
        "Cash Tendered: $70.00",
        "Change: $0.46",
        "",
        "Thanks for visiting Countertop Cove!",
    ]

    img_path, _line_positions, _img_w, _img_h, _margin_x = render_receipt_image(
        lines, "_scanned_no_ocr_receipt_tmp.png"
    )

    # --- Build the PDF: full-page image only, no text layer at all ---
    pdf_path = path("receipt-scanned-no-ocr.pdf")
    page_w, page_h = letter
    c = canvas.Canvas(pdf_path, pagesize=letter)
    c.drawImage(img_path, 0, 0, width=page_w, height=page_h)
    c.showPage()
    c.save()

    os.remove(img_path)
    print("wrote", pdf_path)


# ---------------------------------------------------------------------------
# 4. Self-contained HTML "emailed invoice" — HomeWorks Direct / AquaPure Filter
# ---------------------------------------------------------------------------
def make_html_invoice():
    html = """<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Your HomeWorks Direct Order Confirmation #HWD-55214</title>
<style>
  body { font-family: Arial, Helvetica, sans-serif; background: #f2f2f2; margin: 0; padding: 24px; }
  .email { max-width: 600px; margin: 0 auto; background: #ffffff; border: 1px solid #ddd; }
  .header { background: #1b6f5c; color: #ffffff; padding: 20px; }
  .header h1 { margin: 0; font-size: 20px; }
  .body { padding: 24px; color: #222; }
  table { width: 100%; border-collapse: collapse; margin-top: 16px; }
  td, th { text-align: left; padding: 8px 4px; border-bottom: 1px solid #eee; }
  .total-row td { font-weight: bold; border-top: 2px solid #1b6f5c; }
  .footer { padding: 16px 24px; font-size: 12px; color: #888; }
</style>
</head>
<body>
  <div class="email">
    <div class="header">
      <h1>HomeWorks Direct</h1>
      <div>Order Confirmation</div>
    </div>
    <div class="body">
      <p><strong>From:</strong> billing@homeworksdirect.example<br>
         <strong>Subject:</strong> Your HomeWorks Direct Order Confirmation #HWD-55214</p>

      <p>Order #HWD-55214<br>
         Order Date: 2026-05-30</p>

      <table>
        <tr><th>Item</th><th>Model</th><th>Serial Number</th><th>Qty</th><th>Price</th></tr>
        <tr>
          <td>AquaPure Countertop Water Filter</td>
          <td>AP-CTF-200</td>
          <td>AQP200-2026-118825</td>
          <td>1</td>
          <td>$129.00</td>
        </tr>
        <tr><td colspan="4">Shipping (Free Shipping)</td><td>$0.00</td></tr>
        <tr><td colspan="4">Tax</td><td>$9.03</td></tr>
        <tr class="total-row"><td colspan="4">Total</td><td>$138.03</td></tr>
      </table>

      <p>Ships to: [Address on file]</p>
      <p>Thank you for your order!</p>
    </div>
    <div class="footer">
      HomeWorks Direct &middot; 7 Fixture Row, Pipeline, ST 00003 &middot;
      This is a fictional test invoice, not a real transaction.
    </div>
  </div>
</body>
</html>
"""
    with open(path("receipt-email.html"), "w", encoding="utf-8") as f:
        f.write(html)
    print("wrote", path("receipt-email.html"))


# ---------------------------------------------------------------------------
# Corrupted variants — truncate to ~55% of original size, then append random
# garbage bytes. Breaks structured formats (PDF/DOCX) and makes the HTML/text
# invalid, simulating an incomplete transfer or bit-rot, for validation tests.
# ---------------------------------------------------------------------------
def make_corrupt_variant(good_name, corrupt_name):
    good_path = path(good_name)
    with open(good_path, "rb") as f:
        data = f.read()
    keep = int(len(data) * 0.55)
    garbage = bytes(random.randint(0, 255) for _ in range(256))
    corrupted = data[:keep] + garbage
    with open(path(corrupt_name), "wb") as f:
        f.write(corrupted)
    print("wrote", path(corrupt_name), f"({len(data)} -> {len(corrupted)} bytes)")


# HTML gets its own, more aggressive corruption: truncate+garbage-tail (like
# the other formats) isn't enough to break it, because HTML is plain text —
# Google's HTML-to-Doc converter parses whatever tag soup survives and still
# recovers real words from the untouched 55% prefix. Replacing the entire
# file with random bytes guarantees there's no coherent text left to recover.
def make_corrupt_html_variant(good_name, corrupt_name):
    good_path = path(good_name)
    size = os.path.getsize(good_path)
    garbage = bytes(random.randint(0, 255) for _ in range(size))
    with open(path(corrupt_name), "wb") as f:
        f.write(garbage)
    print("wrote", path(corrupt_name), f"(fully junk, {size} bytes)")


def main():
    random.seed(20260314)  # deterministic corruption across regenerations
    make_textual_pdf()
    make_word_doc()
    make_scanned_pdf()
    make_html_invoice()
    make_scanned_no_ocr_pdf()

    make_corrupt_variant("receipt-textual.pdf", "receipt-textual-corrupt.pdf")
    make_corrupt_variant("receipt-word.docx", "receipt-word-corrupt.docx")
    make_corrupt_variant("receipt-scanned.pdf", "receipt-scanned-corrupt.pdf")
    make_corrupt_html_variant("receipt-email.html", "receipt-email-corrupt.html")


if __name__ == "__main__":
    main()
