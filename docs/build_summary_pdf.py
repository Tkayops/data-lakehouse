#!/usr/bin/env python3
"""Builds docs/Data-Lakehouse-Summary.pdf: the two-page summary of the full documentation.

    uv run --no-project --with reportlab python docs/build_summary_pdf.py

Same fonts and palette as build_pdf.py. Fails if the summary runs past two pages.
"""
import pathlib
import re
from xml.sax.saxutils import escape

from reportlab.graphics.shapes import Drawing, Line, Polygon, Rect, String
from reportlab.lib import colors
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (BaseDocTemplate, Frame, HRFlowable, KeepTogether, NextPageTemplate, PageBreak, PageTemplate,
                                Paragraph, Table, TableStyle)

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "Data-Lakehouse-Summary.pdf"
VERSION, DATE = "1.5", "17 November 2026"

FONTS = pathlib.Path("/usr/share/fonts/truetype/noto")
pdfmetrics.registerFont(TTFont("Sans", str(FONTS / "NotoSans-Regular.ttf")))
pdfmetrics.registerFont(TTFont("Sans-Bold", str(FONTS / "NotoSans-Bold.ttf")))
pdfmetrics.registerFont(TTFont("Sans-Italic", str(FONTS / "NotoSans-Italic.ttf")))
pdfmetrics.registerFont(TTFont("Mono", str(FONTS / "NotoSansMono-Regular.ttf")))
pdfmetrics.registerFont(TTFont("Sym", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"))
pdfmetrics.registerFontFamily("Sans", normal="Sans", bold="Sans-Bold", italic="Sans-Italic", boldItalic="Sans-Bold")

INK, MUTED, LINE, TINT = colors.HexColor("#13201E"), colors.HexColor("#55665F"), colors.HexColor("#D2DBD8"), colors.HexColor("#EEF3F1")
ACCENT, ACCENT_SOFT = colors.HexColor("#0C6670"), colors.HexColor("#DCEDEE")
STRIPE = colors.HexColor("#F6F9F8")
BAND = 34 * mm  # title band on page 1

MARGIN = 16 * mm
WIDTH = A4[0] - 2 * MARGIN
S = {
    "title": ParagraphStyle("title", fontName="Sans-Bold", fontSize=21, leading=25, textColor=INK),
    "subtitle": ParagraphStyle("subtitle", fontName="Sans", fontSize=9.5, leading=13, textColor=MUTED, spaceAfter=6),
    "h2": ParagraphStyle("h2", fontName="Sans-Bold", fontSize=11, leading=14, textColor=ACCENT, spaceBefore=9, spaceAfter=2, keepWithNext=1),
    "lead": ParagraphStyle("lead", fontName="Sans", fontSize=9.6, leading=13.8, textColor=INK, spaceAfter=7),
    "body": ParagraphStyle("body", fontName="Sans", fontSize=8.8, leading=12.4, textColor=INK, spaceBefore=4, spaceAfter=3),
    "bullet": ParagraphStyle("bullet", fontName="Sans", fontSize=8.8, leading=12.2, textColor=INK, leftIndent=10, bulletIndent=1, spaceAfter=2.5),
    "small": ParagraphStyle("small", fontName="Sans", fontSize=7.4, leading=10, textColor=MUTED, spaceBefore=3, spaceAfter=2),
    "cell": ParagraphStyle("cell", fontName="Sans", fontSize=8, leading=10.4, textColor=INK),
    "cellr": ParagraphStyle("cellr", fontName="Sans", fontSize=8, leading=10.4, textColor=INK, alignment=2),
    "cellb": ParagraphStyle("cellb", fontName="Sans-Bold", fontSize=8, leading=10.4, textColor=INK),
    "head": ParagraphStyle("head", fontName="Sans-Bold", fontSize=6.8, leading=9, textColor=MUTED),
    "tile_k": ParagraphStyle("tile_k", fontName="Sans-Bold", fontSize=6.8, leading=9, textColor=MUTED),
    "tile_v": ParagraphStyle("tile_v", fontName="Sans-Bold", fontSize=10.5, leading=13, textColor=INK),
    "tile_s": ParagraphStyle("tile_s", fontName="Sans", fontSize=7.4, leading=9.6, textColor=MUTED),
}


def md(text: str) -> str:
    """Escape for reportlab, then allow **bold** and `code`."""
    t = escape(text)
    t = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", t)
    t = re.sub(r"`(.+?)`", r"<font face='Mono' size='7.5'>\1</font>", t)
    return t.replace("→", "<font face='Sym'>→</font>")


def P(text, style="body"):
    return Paragraph(md(text), S[style])


def bullets(items):
    return [Paragraph(md(i), S["bullet"], bulletText="•") for i in items]


def H2(text):
    return [Paragraph(escape(text), S["h2"]),
            HRFlowable(width="100%", thickness=0.8, color=ACCENT, spaceBefore=0, spaceAfter=5)]


def table(rows, widths, bold_first=True, right=()):
    """`right` lists column indexes to right-align."""
    data = [[Paragraph(md(str(v)).upper(), S["head"]) for v in rows[0]]]
    for row in rows[1:]:
        data.append([Paragraph(md(str(v)), S["cellr"] if c in right else S["cellb"] if (bold_first and c == 0) else S["cell"])
                     for c, v in enumerate(row)])
    t = Table(data, colWidths=[w * WIDTH for w in widths], repeatRows=1)
    style = [("VALIGN", (0, 0), (-1, -1), "TOP"), ("LINEBELOW", (0, 0), (-1, -1), 0.4, LINE),
             ("BACKGROUND", (0, 0), (-1, 0), TINT), ("LINEBELOW", (0, 0), (-1, 0), 0.8, MUTED),
             ("TOPPADDING", (0, 0), (-1, -1), 3.6), ("BOTTOMPADDING", (0, 0), (-1, -1), 3.6),
             ("LEFTPADDING", (0, 0), (-1, -1), 5), ("RIGHTPADDING", (0, 0), (-1, -1), 5)]
    style += [("BACKGROUND", (0, r), (-1, r), STRIPE) for r in range(2, len(rows), 2)]
    t.setStyle(TableStyle(style))
    return t


def tiles(items):
    """A row of status tiles: (label, value, note)."""
    cells = [[Paragraph(escape(k).upper(), S["tile_k"]), Paragraph(md(v), S["tile_v"]), Paragraph(md(n), S["tile_s"])]
             for k, v, n in items]
    t = Table([cells], colWidths=[WIDTH / len(items)] * len(items))
    style = [("VALIGN", (0, 0), (-1, -1), "TOP"), ("BACKGROUND", (0, 0), (-1, -1), TINT),
             ("TOPPADDING", (0, 0), (-1, -1), 6), ("BOTTOMPADDING", (0, 0), (-1, -1), 7),
             ("LEFTPADDING", (0, 0), (-1, -1), 7), ("RIGHTPADDING", (0, 0), (-1, -1), 7)]
    style += [("LINEAFTER", (i, 0), (i, 0), 2, colors.white) for i in range(len(items) - 1)]
    t.setStyle(TableStyle(style))
    return t


def flow_drawing():
    """Sources, capture, lakehouse, serve: left to right."""
    W, H = WIDTH, 112
    d = Drawing(W, H)

    def box(x, y, w, h, fill=colors.white, stroke=LINE, sw=0.8):
        d.add(Rect(x, y, w, h, rx=4, ry=4, fillColor=fill, strokeColor=stroke, strokeWidth=sw))

    def text(x, y, s, size=7.4, bold=False, color=INK):
        d.add(String(x, y, s, fontName="Sans-Bold" if bold else "Sans", fontSize=size, fillColor=color))

    def arrow(x1, x2, y):
        d.add(Line(x1, y, x2 - 4, y, strokeColor=MUTED, strokeWidth=0.9))
        d.add(Polygon([x2 - 5, y + 2.6, x2 - 5, y - 2.6, x2, y], fillColor=MUTED, strokeColor=None))

    top, h = 104, 96
    xs, widths = [0, 78, 190, 358], [66, 100, 150, 0]
    widths[3] = W - xs[3]
    # sources
    box(xs[0], top - h, widths[0], h)
    text(xs[0] + 6, top - 13, "Sources", 8, True)
    for i, s in enumerate(["EHR", "Billing", "ERP", "Lab system", "HIE, files", "Paper scans"]):
        text(xs[0] + 6, top - 28 - 12 * i, s, color=MUTED)
    arrow(xs[0] + widths[0], xs[1], top - h / 2)
    # capture: change logs, and OCR for paper
    box(xs[1], top - h, widths[1], h)
    text(xs[1] + 6, top - 13, "Capture", 8, True)
    for i, s in enumerate(["Debezium: change logs", "from each database", "OCR: Tika + Tesseract", "for paper (planned)",
                           "Apache Kafka: 7-day", "replay of everything"]):
        text(xs[1] + 6, top - 28 - 12 * i, s, 7.2, color=MUTED)
    # lakehouse: raw lake above, curated layer below
    text(xs[2], top + 2.5, "LAKEHOUSE", 6.2, True, MUTED)
    box(xs[2], top - 34, widths[2], 34, fill=TINT)
    text(xs[2] + 6, top - 13, "Raw lake: Apache Iceberg", 7.8, True)
    text(xs[2] + 6, top - 26, "every change, full history, open format", 7, color=MUTED)
    box(xs[2], top - h, widths[2], 56, fill=TINT)
    text(xs[2] + 6, top - 52, "Curated: PostgreSQL 18", 7.8, True)
    for i, s in enumerate(["staging, core + 8 domain schemas", "mart (dashboards), ml (de-identified)", "tested, then one-step publish"]):
        text(xs[2] + 6, top - 64 - 11 * i, s, 7, color=MUTED)
    arrow(xs[1] + widths[1], xs[2], top - 17)
    arrow(xs[1] + widths[1], xs[2], top - 68)
    # serve: three boxes fed from the curated layer
    bh, bgap = 28, 6
    bus = xs[3] - 9
    d.add(Line(xs[2] + widths[2], top - 68, bus, top - 68, strokeColor=MUTED, strokeWidth=0.9))
    d.add(Line(bus, top - bh / 2, bus, top - bh / 2 - 2 * (bh + bgap), strokeColor=MUTED, strokeWidth=0.9))
    serve = [("Data API + OPA policy check", "FHIR R4, notes search, all audited", True),
             ("Apache Superset", "5 dashboards on the mart only", False),
             ("JupyterHub + MLflow", "ml and omop schemas, own network", False)]
    for i, (name, note, hi) in enumerate(serve):
        y = top - bh - i * (bh + bgap)
        box(xs[3], y, widths[3], bh, fill=ACCENT_SOFT if hi else colors.white, stroke=ACCENT if hi else LINE, sw=1.4 if hi else 0.8)
        text(xs[3] + 6, y + bh - 11, name, 7.8, True)
        text(xs[3] + 6, y + 6, note, 7, color=MUTED)
        arrow(bus, xs[3], y + bh / 2)
    return d


def footer(canv, doc):
    canv.saveState()
    canv.setStrokeColor(LINE)
    canv.setLineWidth(0.5)
    canv.line(MARGIN, 12.5 * mm, A4[0] - MARGIN, 12.5 * mm)
    canv.setFont("Sans", 7)
    canv.setFillColor(MUTED)
    canv.drawString(MARGIN, 9 * mm, f"Data Lakehouse · Summary · Version {VERSION} · {DATE} · Synthetic demo data only")
    canv.drawRightString(A4[0] - MARGIN, 9 * mm, f"Page {doc.page} of 2")
    canv.restoreState()


def first_page(canv, doc):
    canv.saveState()
    canv.setFillColor(ACCENT)
    canv.rect(0, A4[1] - BAND, A4[0], BAND, stroke=0, fill=1)
    canv.setFillColor(colors.HexColor("#A9D8DC"))
    canv.setFont("Sans-Bold", 7.5)
    canv.drawString(MARGIN, A4[1] - 11 * mm, "TWO-PAGE SUMMARY")
    canv.setFillColor(colors.white)
    canv.setFont("Sans-Bold", 25)
    canv.drawString(MARGIN, A4[1] - 21 * mm, "Data Lakehouse")
    canv.setFillColor(ACCENT_SOFT)
    canv.setFont("Sans", 9)
    canv.drawString(MARGIN, A4[1] - 28 * mm, f"Version {VERSION} · {DATE} · Full detail in the system documentation")
    canv.restoreState()
    footer(canv, doc)


def later_page(canv, doc):
    canv.saveState()
    canv.setFillColor(ACCENT)
    canv.rect(0, A4[1] - 6 * mm, A4[0], 6 * mm, stroke=0, fill=1)
    canv.restoreState()
    footer(canv, doc)


story = [NextPageTemplate("later"),
         P("One governed data lakehouse for clinical care, investigations, pharmacy, finance, sales, claims and insurance, "
           "procurement and hospital operations. Raw changes are kept in Apache Iceberg on object storage; tested, curated tables "
           "are published to PostgreSQL. People reach the data only through a FHIR R4 API that checks policy on every request, "
           "through de-identified dashboards, or through de-identified ML and OMOP research zones. Partners receive consented "
           "records through a FHIR exchange server. Everything is open source.", "lead"),
         tiles([("Phase 1: platform", "Built, tested", "Lakehouse, pipeline, policy, API, dashboards, backups, monitoring"),
                ("Phases 2 and 3", "Built, tested", "ML zone and first model; FHIR exchange, OMOP research model, notes search"),
                ("Automated tests", "All pass", "118 policy · 372 data · 39 API · 800 FHIR resources, 0 errors"),
                ("Server cost", "$400 per month", "One cloud server runs every service; no licence fees")]),
         *H2("How data flows"),
         flow_drawing(),
         P("Users sign in with Keycloak and reach the API through Apache APISIX. Apache Airflow runs the build every 15 minutes, "
           "watched by Prometheus and Grafana. OCR for scanned paper (Apache Tika with Tesseract) is planned.", "small"),
         *H2("The domains, in one database, with real links"),
         table([["Domain", "Holds", "Linked to the rest by"],
                ["Clinical, inpatient", "Admissions, diagnoses, vital signs", "Encounter and patient in `core`"],
                ["Clinical, outpatient", "Visits, no-shows, diagnoses", "Encounter and patient in `core`"],
                ["Claims", "Cover, claims, pre-authorisations, benefits", "Claim → encounter: which stays were claimed or denied"],
                ["Finance", "Invoices, itemised charges, payments", "Invoice → claim, encounter, customer"],
                ["Sales", "Customers, orders, order lines", "Customer → invoice: revenue by corporate client"],
                ["Procurement", "Purchase orders, receipts, stock", "Product, vendor and facility in `core`"],
                ["Investigations", "Lab and imaging orders, results, reports", "Order → encounter: the tests each visit needed"],
                ["Pharmacy", "Medicines, prescriptions, dispensing", "Prescription → encounter; stock from procurement"],
                ["Operations", "Assets, devices, beds, staffing, utilities", "Facility in `core`; wards for bed occupancy"]],
               [0.2, 0.36, 0.44]),
         P("103 foreign keys join the domains, so a stay can be followed from admission to tests, medicines, claim and cash.", "small"),
         *H2("How access is governed"),
         *bullets([
             "**Every API read is decided twice.** Open Policy Agent checks role, SMART scope, purpose of use, the patient's FHIR "
             "Consent and the record's confidentiality and sensitivity labels; then PostgreSQL row-level security filters every row.",
             "**Fails closed.** If the policy engine or the audit log is unavailable, no data is returned. Every call, including "
             "denials, is written as a FHIR AuditEvent before data leaves.",
             "**Least data by default.** Columns are masked by access level; dashboards show only de-identified aggregates with "
             "counts under 5 hidden; emergency access is alerted and reviewed.",
             "**Recoverable.** Changes are archived every 60 seconds and fully backed up nightly; a restore drill rebuilt the database "
             "and matched it to live. Every service restarts by itself after a reboot.",
         ])]

page2 = [*H2("Added from the planning whiteboard"),
         *bullets([
             "**Costs and insurance:** bills split into 11 cost categories; cover type, limits and premiums; pre-authorisations "
             "(amount, purpose, approver); benefits used and remaining each year.",
             "**Investigations and theatre:** a lab system as a new source (LOINC tests, results, reports, copies as evidence); "
             "operations, theatre bookings, discharge summaries, symptoms and advice.",
             "**Pharmacy and operations:** medicines and their molecules, prescriptions, dispensing and stock-outs; assets and "
             "medical devices, maintenance, ward beds, staffing and utilities.",
         ]),
         *H2("Phase 2: machine learning"),
         *bullets([
             "**Training data and workbench:** 908 de-identified, consent-filtered discharges; JupyterHub and MLflow on their own "
             "network, unable to reach Kafka, the API or the sources (tested).",
             "**First model, 30-day readmission risk:** registered with a model card and accuracy by age, sex and facility; AUROC "
             "0.42 on synthetic data (0.5 is chance), as expected. Not approved: a named person must approve each version.",
         ]),
         *H2("What testing showed"),
         table([["Area", "Result"],
                ["Policy and access", "118 OPA tests and 39 API tests pass: every role end to end, consent, break-glass, labels, injection, fail-closed"],
                ["Data quality", "319 curated-layer tests gate every publish; 53 ML-zone and OMOP tests check de-identification"],
                ["Phase 3", "Partner sees only consented records, others refused, withdrawals removed within the hour; notes search refused where text is masked"],
                ["Standards", "800 FHIR R4 resources of 17 types validated with 0 errors; a deliberately broken resource is rejected"],
                ["Recovery", "Restore drill matches live; raw archive matches Kafka; full recovery after a real reboot"],
                ["ML workbench", "Example notebook runs in a live kernel; 5 identifiable schemas refused; 7 internal services unreachable"]],
               [0.2, 0.8]),
         *H2("Defects found and fixed"),
         table([["Defect", "Fixed by"],
                ["A consent rule hid every patient's data (it failed safe)", "Rule corrected and re-tested"],
                ["Dashboard showed a 1.1% claim denial rate against a true 9.4%", "Rates calculated from true counts"],
                ["Partners could see totals covering other payers", "New policy rule and test"],
                ["Monitoring login and ML login could read patient-level data", "Access withdrawn; count-only functions; ML tables only"],
                ["Core services stayed down after a reboot", "Automatic restart on every service; tested with a real reboot"]],
               [0.55, 0.45], bold_first=False),
         *H2("Cost"),
         tiles([("Servers", "$400 per month", "One cloud server (8 vCPU, 32 GB RAM, 250 GB SSD, backup storage) runs every service"),
                ("3-week pilot", "$400", "Runs on the same server, within one month of server time"),
                ("Software licences", "$0", "Every component is open source")]),
         P("Production, for comparison: about $12,800 per month with PostgreSQL, against about $20,100 per month with SQL Server "
           "Enterprise, for servers, storage, network and services. Staff costs are not included.", "small"),
         *H2("Plan and next steps (3-week pilot, two streams in parallel)"),
         table([["", "Platform and data", "Machine learning"],
                ["Done", "Every phase 1 item; phase 3 exchange, OMOP and notes search; 5 dashboards", "Training zone, MLflow, model and card; prediction endpoint (FHIR RiskAssessment); drift report"],
                ["Next", "Connect one real source; set up the server (encrypted disks, hardening, real-data mode); process items", "Approve a model trained on real data; schedule the drift report"],
                ["Then", "Day 15 demo and go or no-go review", "Retrain on real de-identified data; review for approval"],
                ["After the pilot", "OCR for scanned paper; Kubernetes and failover; Apache NiFi; OpenBao", "Apache Spark, Feast, KServe; claim-denial model"]],
               [0.14, 0.43, 0.43])]

doc = BaseDocTemplate(str(OUT), pagesize=A4, leftMargin=MARGIN, rightMargin=MARGIN, topMargin=13 * mm, bottomMargin=16 * mm,
                      title="Data Lakehouse — Summary", author="Data Lakehouse project",
                      subject="Two-page summary of the system documentation")
frame = dict(leftPadding=0, rightPadding=0, topPadding=0, bottomPadding=0)
doc.addPageTemplates([
    PageTemplate("first", [Frame(MARGIN, 16 * mm, WIDTH, A4[1] - BAND - 7 * mm - 16 * mm, id="f1", **frame)], onPage=first_page),
    PageTemplate("later", [Frame(MARGIN, 16 * mm, WIDTH, A4[1] - 13 * mm - 16 * mm, id="f2", **frame)], onPage=later_page),
])
doc.build(story + [PageBreak()] + page2)
pages = doc.page
print(f"wrote {OUT.relative_to(ROOT)} ({pages} pages)")
if pages > 2:
    raise SystemExit(f"summary runs to {pages} pages; it must fit on 2")
