#!/usr/bin/env python3
"""Builds docs/Data-Lakehouse-Documentation.pdf.

    uv run --no-project --with reportlab python docs/build_pdf.py

Reads docs/data_dictionary.json (exported from the live database) and policy/hdw/data.json (the role matrix),
so the appendices always match what is deployed.
"""
import json
import pathlib
import re
from xml.sax.saxutils import escape

from reportlab.graphics.shapes import Drawing, Group, Line, Polygon, Rect, String
from reportlab.lib import colors
from reportlab.lib.enums import TA_LEFT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (BaseDocTemplate, CondPageBreak, Frame, HRFlowable, KeepTogether, NextPageTemplate, PageBreak,
                                PageTemplate, Paragraph, Preformatted, Spacer, Table, TableStyle)
from reportlab.platypus.tableofcontents import TableOfContents

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "Data-Lakehouse-Documentation.pdf"
VERSION, DATE = "1.5", "17 November 2026"

# Fonts and palette -------------------------------------------------------------------------------
FONTS = pathlib.Path("/usr/share/fonts/truetype/noto")
pdfmetrics.registerFont(TTFont("Sans", str(FONTS / "NotoSans-Regular.ttf")))
pdfmetrics.registerFont(TTFont("Sans-Bold", str(FONTS / "NotoSans-Bold.ttf")))
pdfmetrics.registerFont(TTFont("Sans-Italic", str(FONTS / "NotoSans-Italic.ttf")))
pdfmetrics.registerFont(TTFont("Mono", str(FONTS / "NotoSansMono-Regular.ttf")))
# Noto Sans has no arrow glyphs; arrows are set in DejaVu Sans.
pdfmetrics.registerFont(TTFont("Sym", "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"))
pdfmetrics.registerFontFamily("Sans", normal="Sans", bold="Sans-Bold", italic="Sans-Italic", boldItalic="Sans-Bold")

INK, MUTED, LINE, TINT = colors.HexColor("#13201E"), colors.HexColor("#55665F"), colors.HexColor("#D2DBD8"), colors.HexColor("#EEF3F1")
ACCENT, ACCENT_SOFT, FHIR = colors.HexColor("#0C6670"), colors.HexColor("#DCEDEE"), colors.HexColor("#A8420E")
STRIPE = colors.HexColor("#F6F9F8")

S = {
    "title": ParagraphStyle("title", fontName="Sans-Bold", fontSize=30, leading=36, textColor=INK, spaceAfter=10),
    "subtitle": ParagraphStyle("subtitle", fontName="Sans", fontSize=13, leading=19, textColor=MUTED),
    "h1": ParagraphStyle("h1", fontName="Sans-Bold", fontSize=17, leading=22, textColor=INK, spaceBefore=6, spaceAfter=4, keepWithNext=1),
    "h2": ParagraphStyle("h2", fontName="Sans-Bold", fontSize=12, leading=16, textColor=ACCENT, spaceBefore=12, spaceAfter=5, keepWithNext=1),
    "body": ParagraphStyle("body", fontName="Sans", fontSize=9.5, leading=14, textColor=INK, spaceAfter=6, alignment=TA_LEFT),
    "lead": ParagraphStyle("lead", fontName="Sans", fontSize=10.5, leading=15.5, textColor=INK, spaceAfter=8),
    "bullet": ParagraphStyle("bullet", fontName="Sans", fontSize=9.5, leading=13.5, textColor=INK, leftIndent=12, bulletIndent=2, spaceAfter=2),
    "small": ParagraphStyle("small", fontName="Sans", fontSize=8, leading=11, textColor=MUTED, spaceAfter=4),
    "cell": ParagraphStyle("cell", fontName="Sans", fontSize=8, leading=10.5, textColor=INK),
    "cellr": ParagraphStyle("cellr", fontName="Sans", fontSize=8, leading=10.5, textColor=INK, alignment=2),
    "cellb": ParagraphStyle("cellb", fontName="Sans-Bold", fontSize=8, leading=10.5, textColor=INK),
    "head": ParagraphStyle("head", fontName="Sans-Bold", fontSize=7.5, leading=10, textColor=MUTED),
    "headr": ParagraphStyle("headr", fontName="Sans-Bold", fontSize=7.5, leading=10, textColor=MUTED, alignment=2),
    "code": ParagraphStyle("code", fontName="Mono", fontSize=7.5, leading=10, textColor=INK, backColor=TINT,
                           borderPadding=(6, 6, 6, 6), leftIndent=6, rightIndent=6, spaceBefore=4, spaceAfter=10),
    "toc1": ParagraphStyle("toc1", fontName="Sans", fontSize=10, leading=16, textColor=INK),
}
WIDTH = A4[0] - 2 * 20 * mm


def md(text: str) -> str:
    """Escape for reportlab, then allow **bold**, `code` and [text](url)."""
    t = escape(text)
    t = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", t)
    t = re.sub(r"`(.+?)`", r"<font face='Mono' size='8'>\1</font>", t)
    t = re.sub(r"\[(.+?)\]\((https?://[^)]+)\)", r"<link href='\2' color='#0C6670'>\1</link>", t)
    return t.replace("→", "<font face='Sym'>→</font>")


def P(text, style="body"):
    return Paragraph(md(text), S[style])


def bullets(items, style="bullet"):
    return [Paragraph(md(i), S[style], bulletText="•") for i in items]


def numbered(items):
    return [Paragraph(md(i), S["bullet"], bulletText=f"{n}.") for n, i in enumerate(items, 1)]


def code(text):
    return Preformatted(text.strip("\n"), S["code"])


def table(rows, widths, head=True, bold_first=False, size=None, right=(), pad=6, upper=True):
    """A styled table. `right` lists column indexes to right-align (amounts); `pad` and `upper` tighten wide grids. Tables up to 22 rows are kept whole
    (see keep_with_headings); longer ones split and repeat their header row on each page."""
    cell, cellb, cellr = S["cell"], S["cellb"], S["cellr"]
    if size:
        cell = ParagraphStyle("c2", parent=cell, fontSize=size, leading=size * 1.3)
        cellb = ParagraphStyle("c3", parent=cellb, fontSize=size, leading=size * 1.3)
        cellr = ParagraphStyle("c4", parent=cellr, fontSize=size, leading=size * 1.3)
    data = []
    for r, row in enumerate(rows):
        out = []
        for c, v in enumerate(row):
            if r == 0 and head:
                text = md(str(v)).upper() if upper else md(str(v))
                out.append(Paragraph(text, S["headr"] if c in right else S["head"]))
            elif c in right:
                out.append(Paragraph(md(str(v)), cellr))
            else:
                out.append(Paragraph(md(str(v)), cellb if (bold_first and c == 0) else cell))
        data.append(out)
    t = Table(data, colWidths=[w * WIDTH for w in widths], repeatRows=1 if head else 0)
    style = [("VALIGN", (0, 0), (-1, -1), "TOP"), ("LINEBELOW", (0, 0), (-1, -1), 0.4, LINE),
             ("TOPPADDING", (0, 0), (-1, -1), 4.5), ("BOTTOMPADDING", (0, 0), (-1, -1), 4.5),
             ("LEFTPADDING", (0, 0), (-1, -1), pad), ("RIGHTPADDING", (0, 0), (-1, -1), pad)]
    first = 1 if head else 0
    style += [("BACKGROUND", (0, r), (-1, r), STRIPE) for r in range(first + 1, len(rows), 2)]
    if head:
        style += [("BACKGROUND", (0, 0), (-1, 0), TINT), ("LINEBELOW", (0, 0), (-1, 0), 0.8, MUTED)]
    t.setStyle(TableStyle(style))
    t.keep_whole = len(rows) <= 22
    return t


def keep_with_headings(flowables):
    """Wrap each short table, with the heading and intro paragraph just above it, in KeepTogether. Neither a table
    nor its heading is then left stranded at the bottom of a page. Longer tables split, repeating their header."""
    def heading(f):
        return isinstance(f, HRFlowable) or (isinstance(f, Paragraph) and f.style.name in ("h1", "h2"))

    out = []
    for f in flowables:
        if not (isinstance(f, Table) and getattr(f, "keep_whole", False)):
            out.append(f)
            continue
        group = [f]
        if len(out) > 1 and isinstance(out[-1], Paragraph) and out[-1].style.name in ("lead", "body") and heading(out[-2]):
            group.insert(0, out.pop())
        while out and heading(out[-1]):
            group.insert(0, out.pop())
        out.append(KeepTogether(group) if len(group) > 1 else f)
    return out


# Document with numbered headings and a table of contents ------------------------------------------
class Doc(BaseDocTemplate):
    def __init__(self, path):
        super().__init__(str(path), pagesize=A4, leftMargin=20 * mm, rightMargin=20 * mm, topMargin=22 * mm,
                         bottomMargin=20 * mm, title="Data Lakehouse — System documentation",
                         author="Data Lakehouse project", subject="Architecture, build, operations and plan")
        frame = Frame(self.leftMargin, self.bottomMargin, self.width, self.height, id="f")
        self.addPageTemplates([PageTemplate("cover", [frame], onPage=self.cover_page),
                               PageTemplate("body", [frame], onPage=self.body_page)])

    def afterFlowable(self, f):
        if isinstance(f, Paragraph) and f.style.name == "h1":
            text = f.getPlainText()
            key = "h" + str(abs(hash(text)))
            self.canv.bookmarkPage(key)
            self.canv.addOutlineEntry(text, key, level=0)
            self.notify("TOCEntry", (0, text, self.page, key))
        elif isinstance(f, Paragraph) and f.style.name == "h2":
            text = f.getPlainText()
            key = "h" + str(abs(hash(text + str(self.page))))
            self.canv.bookmarkPage(key)
            self.canv.addOutlineEntry(text, key, level=1, closed=True)

    @staticmethod
    def cover_page(canv, doc):
        canv.saveState()
        canv.setFillColor(ACCENT)
        canv.rect(0, A4[1] - 100 * mm, A4[0], 100 * mm, stroke=0, fill=1)
        canv.setFillColor(colors.HexColor("#A9D8DC"))
        canv.setFont("Sans-Bold", 9)
        canv.drawString(20 * mm, A4[1] - 50 * mm, "SYSTEM DOCUMENTATION")
        canv.setFillColor(colors.white)
        canv.setFont("Sans-Bold", 36)
        canv.drawString(20 * mm, A4[1] - 66 * mm, "Data Lakehouse")
        canv.setFillColor(ACCENT_SOFT)
        canv.setFont("Sans", 12.5)
        canv.drawString(20 * mm, A4[1] - 78 * mm, "Architecture, build status, operations, costs and plan")
        canv.setFont("Sans", 9.5)
        canv.drawString(20 * mm, A4[1] - 88 * mm, f"Version {VERSION} · {DATE}")
        canv.setFillColor(MUTED)
        canv.setFont("Sans", 8)
        canv.drawString(20 * mm, 12 * mm, "Synthetic demo data only; no real patient data was used.")
        canv.restoreState()

    @staticmethod
    def body_page(canv, doc):
        canv.saveState()
        canv.setStrokeColor(LINE)
        canv.setLineWidth(0.5)
        canv.line(20 * mm, A4[1] - 15 * mm, A4[0] - 20 * mm, A4[1] - 15 * mm)
        canv.setFont("Sans", 7.5)
        canv.setFillColor(MUTED)
        canv.drawString(20 * mm, A4[1] - 12.5 * mm, "Data Lakehouse · System documentation")
        canv.drawRightString(A4[0] - 20 * mm, A4[1] - 12.5 * mm, f"Version {VERSION} · {DATE}")
        canv.drawRightString(A4[0] - 20 * mm, 11 * mm, f"Page {doc.page}")
        canv.restoreState()


SECTION = [0]
RULE = lambda: HRFlowable(width="100%", thickness=1.2, color=ACCENT, spaceBefore=0, spaceAfter=10)


def H1(text):
    if text.startswith("Appendix"):
        return [CondPageBreak(60 * mm), Paragraph(escape(text), S["h1"]), RULE()]
    SECTION[0] += 1
    return [CondPageBreak(60 * mm), Paragraph(f"{SECTION[0]}. {escape(text)}", S["h1"]), RULE()]


def H2(text):
    return [CondPageBreak(30 * mm), Paragraph(escape(text), S["h2"])]


# Architecture diagram (same layout as the summary document) ---------------------------------------
def architecture_drawing():
    W, H = 760, 640
    scale = WIDTH / W
    d = Drawing(WIDTH, H * scale)
    g = Group()
    g.transform = (scale, 0, 0, scale, 0, 0)
    Y = lambda y: H - y  # SVG-style top-down coordinates

    def box(x, y, w, h, fill=None, stroke=LINE, sw=1):
        g.add(Rect(x, Y(y + h), w, h, rx=8, ry=8, fillColor=fill or colors.white, strokeColor=stroke, strokeWidth=sw))

    def text(x, y, s, size=13, bold=False, color=INK, anchor="start"):
        g.add(String(x, Y(y), s, fontName="Sans-Bold" if bold else "Sans", fontSize=size, fillColor=color, textAnchor=anchor))

    def arrow(x1, y1, x2, y2):
        g.add(Line(x1, Y(y1), x2, Y(y2), strokeColor=MUTED, strokeWidth=1.2))
        if x1 == x2:
            g.add(Polygon([x2 - 4, Y(y2 - 7), x2 + 4, Y(y2 - 7), x2, Y(y2)], fillColor=MUTED, strokeColor=None))
        else:
            g.add(Polygon([x2 - 7, Y(y2) + 4, x2 - 7, Y(y2) - 4, x2, Y(y2)], fillColor=MUTED, strokeColor=None))

    for label, y in [("Sources", 58), ("Ingest", 140), ("Bus", 220), ("Lakehouse", 326), ("Serve", 440), ("Gateway", 526), ("Users", 604)]:
        text(0, y, label, 11.5, color=MUTED)
    for i, s in enumerate(["EHR", "Billing", "ERP", "Lab (LIS)", "HIE, files", "Paper scans"]):
        x = 116 + i * 104.8
        box(x, 32, 92, 40)
        text(x + 46, 57, s, 12, anchor="middle")
    # Three ways in: database change logs, polling and files, and OCR for scanned paper.
    for x, name, note, via in [(116, "Debezium", "database change logs", "change logs"),
                               (327, "Apache NiFi", "sources that cannot stream", "polling, files"),
                               (538, "OCR: Tesseract", "scans to text, reviewed", "scans, faxes")]:
        cx = x + 97
        arrow(cx, 72, cx, 106)
        text(cx + 8, 92, via, 11, color=MUTED)
        box(x, 108, 194, 54)
        text(x + 14, 130, name, bold=True)
        text(x + 14, 148, note, 11, color=MUTED)
        arrow(cx, 162, cx, 194)
    box(116, 196, 616, 40)
    text(424, 221, "Apache Kafka: landing bus with 7-day replay", bold=True, anchor="middle")
    arrow(330, 236, 330, 266)
    arrow(652, 236, 652, 266)
    text(338, 256, "sink", 11, color=MUTED)
    text(660, 256, "archive", 11, color=MUTED)
    box(116, 268, 440, 110, fill=TINT)
    text(130, 292, "PostgreSQL 18: curated, governed tables", bold=True)
    for x, w, s in [(130, 90, "staging"), (238, 190, "core + 8 domain schemas"), (446, 96, "mart")]:
        box(x, 308, w, 32)
        text(x + w / 2, 328, s, 12, anchor="middle")
    arrow(220, 324, 236, 324)
    arrow(428, 324, 444, 324)
    text(130, 364, "governance and audit: consent, policies, AuditEvent", 11, color=MUTED)
    box(572, 268, 160, 44, fill=TINT)
    text(586, 287, "Raw lake: Iceberg", bold=True, size=12)
    text(586, 303, "every change, all history", 11, color=MUTED)
    box(572, 324, 160, 54, fill=TINT)
    text(586, 342, "ML zone", bold=True, size=12)
    text(586, 357, "schema ml, de-identified", 10.5, color=MUTED)
    text(586, 371, "JupyterHub, MLflow", 10.5, color=MUTED)
    arrow(556, 351, 570, 351)
    arrow(266, 378, 266, 410)
    arrow(494, 378, 494, 410)
    text(274, 398, "reads a replica", 11, color=MUTED)
    text(502, 398, "de-identified marts", 11, color=MUTED)
    box(116, 412, 300, 56, fill=ACCENT_SOFT, stroke=ACCENT, sw=2)
    text(130, 436, "Data API + OPA policy check", bold=True)
    text(130, 454, "FHIR R4 and datasets, every call audited", 11)
    box(432, 412, 300, 56)
    text(446, 436, "Apache Superset", bold=True)
    text(446, 454, "5 dashboards, 41 charts", 11, color=MUTED)
    arrow(266, 468, 266, 498)
    box(116, 500, 300, 52)
    text(130, 522, "Apache APISIX gateway", bold=True)
    text(130, 540, "TLS, token check, rate limits", 11, color=MUTED)
    box(432, 500, 300, 52)
    text(446, 522, "Keycloak", bold=True)
    text(446, 540, "sign-in, SMART scopes", 11, color=MUTED)
    arrow(266, 552, 266, 582)
    g.add(Line(600, Y(468), 600, Y(484), strokeColor=MUTED, strokeWidth=1.2))
    g.add(Line(600, Y(484), 424, Y(484), strokeColor=MUTED, strokeWidth=1.2))
    arrow(424, 484, 424, 582)
    box(116, 584, 616, 40)
    text(424, 609, "Staff apps, partners and analysts", bold=True, anchor="middle")
    d.add(g)
    return d


# Content ------------------------------------------------------------------------------------------
dd = json.loads((ROOT / "docs" / "data_dictionary.json").read_text())
roles = json.loads((ROOT / "policy" / "hdw" / "data.json").read_text())["roles"]
story = []

# Cover
story += [Spacer(1, 92 * mm),
          table([["Item", "Detail"],
                 ["Scope", "Clinical (inpatient, outpatient), investigations (lab and imaging), pharmacy, finance, sales, claims and insurance, procurement, and hospital operations"],
                 ["Platform", "Apache Iceberg · PostgreSQL 18 · Apache Kafka · Debezium · dbt · Open Policy Agent · FastAPI · Keycloak · Apache APISIX · Apache Superset · JupyterHub · MLflow"],
                 ["Standard", "HL7 FHIR R4 (4.0.1) for access policy, resources, consent, audit and provenance"],
                 ["Status", "Phase 1 built and tested for the pilot. Phase 2 (ML) built and tested on synthetic data: training data, workbench, model registry and the first model. Next: the prediction endpoint and a real source"]], [0.18, 0.82], bold_first=True),
          NextPageTemplate("body"), PageBreak()]

toc = TableOfContents()
toc.levelStyles = [S["toc1"]]
story += [Paragraph("Contents", S["h1"].clone("toch", spaceAfter=12)), toc, PageBreak()]

# 1 Executive summary
story += H1("Executive summary")
story += [P("The data lakehouse brings the hospital's domains together in two tiers: every raw change kept in Apache "
            "Iceberg tables on object storage, and curated, governed tables in PostgreSQL. Every read "
            "passes a FHIR-based policy check and is audited. Phase 1 is built and tested for the pilot, including backups "
            "with a restore drill, monitoring, a raw archive and FHIR validation. Phase 2 adds de-identified training data, a "
            "notebook workbench, a model registry and the first model. The data map from the planning whiteboard is built: itemised "
            "costs, insurance benefits, investigations, procedures and theatre, pharmacy, and hospital operations. Phase 3 is "
            "built too: a FHIR exchange server for partners, the OMOP research model and search over clinical notes. 118 policy "
            "tests, 372 data tests and 39 API tests pass.", "lead")]
story += bullets([
    "**What it does:** pulls data from existing systems through change-data-capture (and, planned, OCR for scanned paper), checks it, publishes it in one transaction, "
    "and serves it through a FHIR R4 API and dashboards. Access follows roles, purpose of use, patient consent and sensitivity labels.",
    "**Decisions made:** PostgreSQL 18 instead of SQL Server, with no licence fees. Everything else uses the recommended defaults. Phases 1 and 2 run in parallel as a 3-week pilot.",
    "**Server cost for testing:** $400 per month for one cloud server that runs every service, including the ML workbench. "
    "No software licences are needed.",
    "**Phase 2 (ML):** a de-identified, consent-filtered training table (908 discharges); JupyterHub and MLflow on their own "
    "network; a 30-day readmission model registered with a model card. On synthetic data the model is at chance level, as "
    "expected: the platform, not the model, is what was tested. No model is approved for use.",
    "**Testing found defects, all fixed:** a consent rule that hid too much (it failed safe); small-count suppression "
    "that understated the claim denial rate (1.1% shown against a true 9.4%); an ML login that could read every "
    "identifiable table; and core services that stayed down after a reboot.",
    "**Before real patient data:** backups, the restore drill and monitoring are in place. Disk encryption and a secrets "
    "manager are still to be built.",
])

# 2 Scope
story += H1("Scope and requirements")
story += [P("The system must host five critical domains, keep them linked, govern every access with FHIR-based policy, "
            "expose one API, provide dashboards, and pull data from other databases. The data must also be ready for AI and ML.")]
story += [table([["Domain", "Covers", "Main FHIR resources"],
                 ["Clinical, inpatient", "Admissions, diagnoses, vital signs, discharges", "Encounter (IMP), Condition, Observation"],
                 ["Clinical, outpatient", "Visits, appointments, no-shows, diagnoses", "Encounter (AMB), Condition"],
                 ["Finance", "Invoices, payments, general ledger, budgets", "Invoice, Account, PaymentReconciliation"],
                 ["Sales", "Customers, orders, products and packages", "ChargeItemDefinition (mostly served as datasets)"],
                 ["Claims", "Coverage, claims and lines, remittances, denials", "Claim, Coverage, ClaimResponse"],
                 ["Procurement", "Suppliers, purchase orders, receipts, stock", "SupplyRequest, SupplyDelivery (planned)"],
                 ["Investigations", "Lab and imaging orders, results with reference ranges, reports, copies kept as evidence", "ServiceRequest, Observation, DiagnosticReport, DocumentReference"],
                 ["Pharmacy", "Medicines and their molecules, prescriptions, dispensing, stock-outs", "Medication, MedicationRequest, MedicationDispense"],
                 ["Operations", "Assets and medical devices, maintenance, ward beds, staffing, utilities", "Device, Location (no patient data)"]],
                [0.2, 0.42, 0.38], bold_first=True)]
story += H2("Quality requirements")
story += bullets([
    "**Speed:** 95% of single-record reads under 300 ms. Dashboards read pre-aggregated views. Heavy ML scans never touch the primary database.",
    "**Availability:** 99.9% a month in production, with automatic database failover in under 60 seconds and no committed data lost.",
    "**Reliability:** sources are read once into Kafka and can be replayed for 7 days. A publish happens only when every data test passes.",
    "**Open source first:** Apache projects where they are the strongest option, and other open-source tools where clearly better.",
])

# 3 Architecture (on its own page, so the heading, introduction and diagram stay together)
story += [PageBreak()]
story += H1("Architecture")
story += [P("Data enters once through Kafka and is kept in two tiers: the raw lake (Apache Iceberg on object storage) holds "
            "every change, and PostgreSQL holds the curated, tested tables. It reaches people only through the policy-checked "
            "Data API or de-identified dashboard views; the ML zone works on a de-identified copy, on its own network.", "lead"),
          architecture_drawing(),
          P("Figure 1. Layers from source systems to users. The Data API (highlighted) is where every access decision is enforced.", "small")]
story += H2("Layers")
story += [table([["Layer", "Components", "Responsibility"],
                 ["Ingest", "Debezium; Apache NiFi; OCR with Tesseract", "Read changes from source databases; poll sources that cannot stream changes; turn scanned paper and faxes into text"],
                 ["Bus", "Apache Kafka", "Durable landing for all data and audit events; 7-day replay"],
                 ["Lakehouse", "Apache Iceberg on object storage; PostgreSQL 18, dbt", "Raw lake: every change, all history, in an open format. Curated layer: staging mirror, conformed core, five domain schemas, marts, governance, audit, history"],
                 ["Policy", "Open Policy Agent, PostgreSQL row-level security", "Decide each request; filter rows inside every query"],
                 ["Serve", "Data API (FastAPI), Valkey cache, Apache Superset, HAPI FHIR exchange server", "FHIR R4, dataset and notes-search endpoints; dashboards on marts; records for partners"],
                 ["Gateway", "Apache APISIX, Keycloak; TLS proxy in real-data mode", "Token validation, rate limits; sign-in with one-time codes, SMART scopes; TLS 1.2+"],
                 ["ML and research", "dbt ML and OMOP models, JupyterHub, MLflow", "De-identified training data and OMOP research model, notebooks, experiments, model registry and approval"],
                 ["Operate", "Apache Airflow, dbt tests, Prometheus/Grafana, OpenSearch with Fluent Bit, OpenBao", "Scheduling, data quality, metrics, audit search, secrets"]],
                [0.13, 0.35, 0.52], bold_first=True)]

# 4 Technology
story += H1("Technology stack")
story += [P("Every component is open source. Status shows what exists today: built and tested, configured, or planned.")]
story += [table([["Layer", "Choice", "Licence", "Status"],
                 ["Curated layer", "PostgreSQL 18 (CloudNativePG in production)", "PostgreSQL", "Built, tested"],
                 ["Change-data-capture", "Debezium 3.7", "Apache-2.0", "Built, tested"],
                 ["Landing bus", "Apache Kafka 4.4 (KRaft)", "Apache-2.0", "Built, tested (1 broker locally)"],
                 ["Transformation and tests", "dbt Core 1.11 with dbt-postgres", "Apache-2.0", "Built, tested"],
                 ["Policy engine", "Open Policy Agent 1.22", "Apache-2.0", "Built, tested"],
                 ["Data API", "Python 3.12, FastAPI, asyncpg", "MIT", "Built, tested"],
                 ["Cache", "Valkey 9", "BSD-3", "Built, tested"],
                 ["Identity", "Keycloak 26.8", "Apache-2.0", "Configured, tested through the gateway"],
                 ["API gateway", "Apache APISIX 3.19 (standalone)", "Apache-2.0", "Configured, tested"],
                 ["Dashboards", "Apache Superset 6.1", "Apache-2.0", "Built; 5 dashboards, every chart's query verified"],
                 ["FHIR exchange", "HAPI FHIR 8.12 JPA server on PostgreSQL", "Apache-2.0", "Built, tested"],
                 ["Research model", "OMOP CDM 5.4, built by dbt; OMOP vocabularies", "Apache-2.0", "Built, tested; vocabulary loader ready, Athena download pending"],
                 ["Notes search", "PostgreSQL full-text search behind the Data API", "PostgreSQL", "Built, tested"],
                 ["Orchestration", "Apache Airflow 3.3", "Apache-2.0", "Built, tested"],
                 ["Ingestion without CDC", "Apache NiFi 2", "Apache-2.0", "Built (19 Nov 2026)"],
                 ["Document OCR", "Tesseract 5 with Poppler", "Apache-2.0 / GPL-2.0", "Built, tested"],
                 ["Raw lake", "Apache Iceberg (pyiceberg), SeaweedFS 4.52 object storage", "Apache-2.0", "Built, tested"],
                 ["Backups", "Barman Cloud to object storage (CloudNativePG in production)", "GPL-3.0 / Apache-2.0", "Built, restore drill passed"],
                 ["FHIR validation", "HL7 FHIR validator (HAPI 7.0.2)", "Apache-2.0", "Built, tested"],
                 ["Monitoring", "Prometheus, Grafana, postgres and Kafka exporters", "Apache-2.0 / AGPL-3.0", "Built, tested"],
                 ["Notebooks", "JupyterHub 5.4 (one container, Keycloak sign-in)", "BSD-3", "Built, tested (dev and Keycloak sign-in)"],
                 ["Experiments and model registry", "MLflow 3.17", "Apache-2.0", "Built, tested"],
                 ["ML libraries", "scikit-learn 1.9, pandas 3.1; models saved with skops", "BSD-3 / MIT", "Built, tested"],
                 ["Drift monitoring", "Evidently 0.7.23 (own image, pandas 2.3)", "Apache-2.0", "Built, tested"],
                 ["Scale-out ML", "Apache Spark, Feast, KServe", "Apache-2.0", "After the pilot"],
                 ["Secrets, audit search", "OpenBao 2.7; OpenSearch 3.8 with Fluent Bit 5.1", "MPL-2.0 / Apache-2.0", "Built, tested"]],
                [0.22, 0.4, 0.18, 0.2], bold_first=True)]

# 5 Data model
story += H1("Data model")
story += [P("All domains are schemas in one PostgreSQL database named `hdw`, so links between domains are real foreign keys "
            "and a point-in-time restore is consistent by construction.", "lead")]
schema_rows = [["Schema", "Purpose", "Tables"]]
purpose = {"core": "Conformed dimensions: patient index, providers, facilities, payers, vendors, products, encounters, code sets",
           "clinical_inpatient": "Admissions, diagnoses, vital signs (partitioned by month)",
           "clinical_outpatient": "Visits and diagnoses", "claims": "Coverage, claims, claim lines, remittances",
           "finance": "Invoices, payments, general ledger, budgets", "sales": "Customers, orders, order lines",
           "procurement": "Purchase orders and lines, goods receipts, stock levels", "mart": "De-identified monthly aggregates for dashboards and KPIs",
           "diagnostics": "Lab and imaging orders, LOINC test definitions, results, reports, copies of records",
           "pharmacy": "Medicines with active ingredients and strengths, prescriptions, dispensing",
           "operations": "Wards and beds, asset register and medical devices, maintenance, staffing, utilities"}
purpose["clinical_inpatient"] = "Admissions, diagnoses, vital signs (partitioned by month), procedures, theatre bookings, discharge summaries"
purpose["clinical_outpatient"] = "Visits (with referral and advice), diagnoses, symptoms"
purpose["claims"] = "Coverage (type, limit, premium), claims and lines, remittances, premium payments, pre-authorisations, benefit balances"
purpose["finance"] = "Invoices with itemised charges by category, payments, general ledger, budgets"
for sch in ["core", "clinical_inpatient", "clinical_outpatient", "diagnostics", "pharmacy", "claims", "finance", "sales", "procurement", "operations", "mart"]:
    schema_rows.append([sch, purpose[sch], str(sum(1 for d in dd if d["domain"] == sch))])
schema_rows += [["governance", "Dataset catalogue, column PII tags, FHIR Consent, research-ID key (owner only)", "4"],
                ["audit", "AuditEvent (monthly partitions), Provenance, pipeline runs, data-quality results", "4"],
                ["staging", "Mirror of every source table (EHR, billing, ERP, lab system), written by the Debezium sink", "47"],
                ["build", "Where dbt builds and tests before publishing", "52"],
                ["history", "Dimension history (dbt snapshots); not exposed to the API", "1"],
                ["ml", "De-identified, consent-filtered training tables (readmission features, cohort flow); read only by hdw_ml", "2"]]
story += [table(schema_rows, [0.2, 0.7, 0.1], bold_first=True, right=(2,))]
story += H2("How the domains link")
story += [table([["Link", "Foreign key", "Question it answers"],
                 ["Clinical → Claims", "claims.claim.encounter_id → core.encounter", "Which admissions and visits were claimed or denied?"],
                 ["Claims → Finance", "finance.payment.remittance_id → claims.remittance", "Days from discharge to cash"],
                 ["Clinical → Finance", "finance.invoice.encounter_id → core.encounter", "Revenue per admission or visit"],
                 ["Sales → Finance", "finance.invoice.customer_id → sales.customer", "Revenue by corporate client"],
                 ["Investigations → Clinical", "diagnostics.service_request.encounter_id → core.encounter", "Which tests each visit or stay needed, and their results"],
                 ["Pharmacy → Clinical", "pharmacy.medication_request.encounter_id → core.encounter", "What was prescribed for each diagnosis, and whether it was dispensed"],
                 ["Finance → Clinical", "finance.charge_item.encounter_id → core.encounter", "What a consultation, test, stay or operation cost"],
                 ["Claims → Clinical", "claims.preauthorization.encounter_id → core.encounter", "Which stays an insurer approved in advance, and for how much"],
                 ["All domains → Core", "patient_id, facility_id, product_id, vendor_id, payer_org", "Consistent people, places and products everywhere"]],
                [0.18, 0.42, 0.4], bold_first=True)]
story += H2("Design choices")
story += bullets([
    "**Afya ID:** every person has one random ID, `AFY-XXXX-XXXX-XXC`, held in `patient_id`. A register (schema `mpi`) links every identifier they are known by (hospital numbers, national ID, SHA and insurance numbers) as keyed hashes; records are matched by identifier, then by a score, and uncertain matches go to a person. Anyone allowed can find a person by any of those numbers (`POST /fhir/Patient/_search`) and pull the whole record (`$everything`).",
    "**Research ID:** a keyed hash (HMAC-SHA256) of the patient ID. The key sits in a table only the owner role can read, and never appears in SQL text or logs. Stay keys for ML use the same key, domain-separated.",
    "**Timestamps:** facts carry the event time, the source-recorded time and the load time, so ML features can be computed as known at the time.",
    "**Performance:** vital signs and audit events are partitioned by month. Patient, encounter and time columns are indexed, and the general ledger uses a BRIN index.",
    "**Labels:** encounters, admissions, visits and claims carry a FHIR confidentiality code (N, R, V) and sensitivity tags (for example HIV, PSY, ETH).",
])

# 6 Policy layer
story += H1("FHIR policy layer")
story += [P("Access is decided twice: once by Open Policy Agent for the whole request, and again by PostgreSQL row-level "
            "security for every row. Both fail closed: if they can't decide, the answer is no.", "lead")]
story += H2("How one request is decided")
story += numbered([
    "The caller signs in to Keycloak and receives a token with roles, SMART scopes, facility, clearance and organisation.",
    "APISIX checks the token signature, audience and expiry, applies rate limits, and forwards the request.",
    "The Data API reads the `X-Purpose-Of-Use` header. For a single patient, it also loads that patient's consents from the Valkey cache.",
    "OPA returns allow or deny, an access level, the columns to mask, row filters and any alerts.",
    "The API opens a read-only transaction, sets the row filters as session settings, and runs the query. Row-level security filters every row.",
    "The API masks columns, writes a FHIR AuditEvent to Kafka (acknowledged by all replicas), and only then returns the data.",
])
story += H2("Checks, in order")
story += [table([["Check", "Rule"],
                 ["Scope", "SMART v2 `user/<Type>.rs` (or v1 `.read`) for FHIR; `hdw/<schema>.read` for datasets; `hdw/mart.read` for aggregates; `hdw/audit.read` for audit"],
                 ["Role", "The role must grant a level other than none on every domain the request touches. The least permissive domain wins."],
                 ["Purpose", "HL7 purpose of use: TREAT, HPAYMT, HOPERAT, HRESCH or ETREAT. Each role allows a fixed list."],
                 ["Consent", "An active FHIR Consent that denies this purpose or this recipient blocks access. Partners also need an active permit for their organisation."],
                 ["Break-glass", "A clinician declaring ETREAT overrides a consent denial for one patient. Access is granted, alerted and audited."],
                 ["Labels", "A record's confidentiality may not exceed the caller's clearance (N < R < V). The caller must hold every sensitivity tag on the record."],
                 ["Minimum necessary", "The access level decides which tagged columns are removed or generalised."]],
                [0.18, 0.82], bold_first=True)]
story += H2("Access levels and masking")
story += [table([["Level", "What the caller gets"],
                 ["full", "Identified records within the role's domain"],
                 ["care_team", "Identified records at the caller's facilities"],
                 ["own", "Records for the caller's own organisation's members (payers)"],
                 ["consent", "Only patients whose Consent permits the caller's organisation (partners, HIEs)"],
                 ["coded", "Codes and dates; free text, phone, email and address removed"],
                 ["masked", "Names, national IDs, contact details, address and free text removed; birth date reduced to year"],
                 ["deidentified", "As masked, and patient IDs replaced with research IDs; filtering by patient is refused"],
                 ["aggregate", "Only the de-identified mart views and KPIs"]],
                [0.18, 0.82], bold_first=True)]
story += H2("Session context read by row-level security")
story += [table([["Setting", "Meaning"],
                 ["app.purpose", "Declared purpose of use; required"],
                 ["app.actor_ids", "Caller's user ID and organisation, matched against consent actors"],
                 ["app.facility_ids", "Facilities the caller may see, or * for all"],
                 ["app.payer_org", "Payer the caller may see, or * for all"],
                 ["app.max_confidentiality", "Highest confidentiality code the caller may see"],
                 ["app.sensitivity", "Sensitivity tags the caller holds"],
                 ["app.consent_permit_org", "When set, only patients with an active permit for this organisation"],
                 ["app.break_glass", "true only for an approved emergency override, with purpose ETREAT"]],
                [0.3, 0.7], bold_first=True),
          P("A missing setting hides every row. 28 policies cover 14 tables; child tables such as diagnoses and claim lines "
            "inherit visibility from their parent row.", "small")]

# 7 Pipeline
story += H1("Data pipeline")
story += [P("Each source follows the same six stages. Kafka keeps everything that arrives for 7 days, so any stage can be "
            "re-run without touching the source again.", "lead")]
story += [table([["Stage", "What happens", "Tool"],
                 ["Capture", "Read each source database's change log; poll sources that cannot stream, with an overlap window", "Debezium; NiFi"],
                 ["Land", "Write every change to a mirror table in `staging`; archive raw events to Iceberg", "Debezium JDBC sink"],
                 ["Validate", "Keys, types, allowed values, code sets and cross-domain links are tested; failing rows block the publish", "dbt tests (207)"],
                 ["Conform", "Map source IDs to the enterprise patient index; map codes; stamp three timestamps; keep dimension history", "dbt models (29) + snapshot"],
                 ["Publish", "Upsert into the live tables and delete removed rows, in foreign-key order, in one transaction", "dbt on-run-end hook"],
                 ["Record", "Write a Provenance record with row counts; refresh the dataset catalogue; alert on failure", "dbt, Airflow"]],
                [0.12, 0.6, 0.28], bold_first=True)]
story += H2("Write-audit-publish")
story += [P("dbt builds every table into the `build` schema and tests it there. The publish step runs only if every model and "
            "test in the run succeeded and every table was rebuilt. Otherwise it logs `PUBLISH SKIPPED` and the live data stays as it was. "
            "This was tested by injecting an unknown diagnosis code: the whole publish was blocked, and the next clean run published.")]
story += H2("Scanned documents (OCR)")
story += [P("Referral letters, lab reports, consent forms, claim forms and supplier invoices often still arrive on paper or by "
            "fax. They get a third way in, alongside change-data-capture and polling:")]
story += numbered([
    "A scan is dropped into an inbox in object storage with a small metadata file naming the patient and the document type "
    "(`scripts/ingest-scans.sh`). The original is kept unchanged, named by its SHA-256.",
    "Tesseract 5 reads each page (PDF pages are first turned into 300 dpi images; a PDF that already carries text is read "
    "directly) and gives the text and a confidence for every word.",
    "The result lands in staging; dbt tests and publishes it to `diagnostics.scanned_document` like every other source, "
    "under row-level security (facility, consent and the patient's labels). Below 80 mean word confidence a document is "
    "published as preliminary and waits for a person, who approves it, corrects its text or rejects it (`scripts/review-scan.sh`).",
    "The API serves it as a FHIR DocumentReference: the original as one attachment and the text as a second one. The text is "
    "free text, so it is masked for every role below care-team level and never reaches the ML zone.",
])
story += [P("Tested with synthetic scans: a clean lab report read at 85% confidence, a degraded fax at 13% went to review and "
            "was corrected, a PDF letter at 94%. Apache Tika was tried and left out: version 4.2 moved its OCR settings to an "
            "engine configuration that does not give word confidence, and it needs about 1 GB more memory.", "small")]
story += H2("Adding a new source")
story += numbered([
    "Store its connection details in the secrets store (`.env` locally, OpenBao in production).",
    "Add a Debezium connector file to `pipeline/connect/`, or a NiFi flow if the source cannot stream changes. Run `scripts/register-connectors.sh`.",
    "Add the new staging tables to `pipeline/dbt/models/build/sources.yml`, and map them in the build models.",
    "Add tests to `schema.yml`. The catalogue refreshes automatically, and new tables appear in `/api/v1/catalog` once published.",
])

# 8 API
story += H1("Data API reference")
story += [P("Base URL behind the gateway: `https://<host>/` (locally `http://localhost:8000`). Every data call needs "
            "`Authorization: Bearer <token>` and `X-Purpose-Of-Use: <code>`. Interactive OpenAPI docs are at `/docs`.", "lead")]
story += [table([["Endpoint", "Returns"],
                 ["GET /health", "Database and policy engine status (no token needed)"],
                 ["GET /fhir/metadata", "FHIR CapabilityStatement (no token needed)"],
                 ["GET /fhir/{type}", "FHIR searchset Bundle, keyset paged. Types: Patient, Encounter, Condition, Observation (lab results, vital signs), ServiceRequest, DiagnosticReport, DocumentReference, Procedure, Medication, MedicationRequest, MedicationDispense, Claim (claims and pre-authorisations), Coverage, Invoice, ChargeItem, Device, Location"],
                 ["GET /fhir/{type}/{id}", "One FHIR resource; 404 if it doesn't exist or isn't visible to the caller"],
                 ["GET /api/v1/catalog", "Datasets the caller may read, with visible and filterable columns"],
                 ["GET /api/v1/datasets/{schema}/{table}", "Rows with column selection, filters, keyset paging and masking"],
                 ["GET /api/v1/kpis/{area}", "12 months of headline figures: inpatient, outpatient, claims, finance, sales, procurement, costs, insurance, investigations, theatre, pharmacy, operations"],
                 ["GET /api/v1/audit", "Audit events; auditor role only"]],
                [0.38, 0.62], bold_first=True)]
story += H2("Search and filter parameters")
story += [table([["Endpoint", "Parameters"],
                 ["Encounter", "patient, class (IMP or AMB), status, date (ge, gt, le, lt prefixes), _count (up to 100), _cursor"],
                 ["Condition", "patient, encounter, code, recorded-date"],
                 ["Coverage, Invoice", "patient, payor or status, date (Invoice)"],
                 ["Claim", "use (claim or preauthorization), patient, insurer, status, created"],
                 ["Observation", "category (laboratory or vital-signs), patient, encounter, code (LOINC), date"],
                 ["ServiceRequest, DiagnosticReport", "patient, encounter, status, code (LOINC), authored or issued"],
                 ["DocumentReference, Procedure", "patient, encounter, date; Procedure also code"],
                 ["Medication, MedicationRequest, MedicationDispense", "code (ATC); patient, encounter, status, medication, authoredon or whenhandedover"],
                 ["ChargeItem", "patient, encounter, code (cost category), entered-date"],
                 ["Device, Location", "organization (facility), type or name, status"],
                 ["Datasets", "columns=a,b · limit · after=<cursor> · <column>=<value> · <time column>__gte / __lte / __gt / __lt"]],
                [0.22, 0.78], bold_first=True)]
story += [P("Only columns listed as filterable in the catalogue can be filtered, and masked columns can never be filtered. "
            "Paging cursors are encrypted and tamper-proof. Table and column names are never taken from the request as SQL.")]
story += H2("Example")
story += [code("""curl -H "Authorization: Bearer $TOKEN" -H "X-Purpose-Of-Use: TREAT" \\
     "http://localhost:8000/fhir/Encounter?class=IMP&date=ge2026-01-01&_count=20"

200 OK  application/fhir+json
{"resourceType": "Bundle", "type": "searchset",
 "link": [{"relation": "next", "url": "...&_cursor=gAAAAAB..."}],
 "entry": [{"resource": {"resourceType": "Encounter", "id": "ehr.ADM000123",
            "status": "finished", "class": {"code": "IMP"},
            "subject": {"reference": "Patient/P8f3a..."},
            "meta": {"security": [{"code": "N"}]}, ...}}]}""")]
story += H2("Errors")
story += [table([["Status", "Meaning"],
                 ["400", "Invalid parameter, unknown column, a filter that isn't allowed, or a bad cursor"],
                 ["401", "Missing, expired or invalid token"],
                 ["403", "Denied by policy; the reasons are listed (FHIR OperationOutcome for /fhir)"],
                 ["404", "Not found, or not visible to the caller"],
                 ["503", "Policy engine or audit log unavailable; no data is returned (fail closed)"]],
                [0.12, 0.88], bold_first=True)]

# 9 Dashboards
story += H1("Dashboards")
story += [P("Apache Superset reads only the `mart` schema, through a login that cannot see any other schema. Users sign in with Keycloak; "
            "their realm role decides which mart views they can use.", "lead")]
story += [table([["Dashboard", "Charts", "Views", "Shown to"],
                 ["Health Overview", "12", "inpatient, outpatient, claims, finance, sales and procurement monthly", "executive, finance"],
                 ["Costs and Insurance", "8", "cost_by_category_monthly, preauthorization_quarterly, insurance_benefits_yearly", "executive, finance"],
                 ["Clinical Services", "8", "investigations_monthly, theatre_monthly, inpatient_bed_occupancy_monthly", "executive, finance, procurement"],
                 ["Pharmacy", "7", "pharmacy_dispensing_monthly, pharmacy_availability_monthly", "executive, finance, procurement"],
                 ["Operations", "6", "operations_assets, operations_staffing_monthly, operations_utilities_monthly", "executive, finance, procurement"]],
                [0.2, 0.08, 0.5, 0.22], bold_first=True)]
story += [P("A role can use a mart view only if its Keycloak role can read every domain the view is built from, and a dashboard "
            "is listed for the roles that can read all of its views. Every chart's query was run through Superset as the read-only "
            "BI login and returns data. Views over tests and prescriptions leave out labelled records (for example HIV viral load "
            "and antiretrovirals). Theatre charts are sparse on demo data: fewer than 5 bookings per theatre per month are hidden.")]
story += [P("**Small-count protection:** in the mart, counts under 5 are hidden. Rates are calculated from the true counts and "
            "hidden when their group is under 5, and dashboards average them weighted by volume. This keeps rates correct: "
            "an earlier version computed rates from already-hidden counts and showed a 1.1% denial rate against a true 9.4%.")]

# 10 Security
story += H1("Security and compliance controls")
story += [table([["Requirement", "Control", "Status"],
                 ["Access control", "Keycloak sign-in with one-time codes (real-data mode); OPA role, scope, purpose and consent checks; row-level security; no database logins for end users", "Built, tested"],
                 ["Minimum necessary", "Field masks by column tag; dashboards on de-identified marts only", "Built"],
                 ["Consent", "FHIR Consent enforced per request and inside multi-patient queries; break-glass alerted", "Built"],
                 ["Audit", "FHIR AuditEvent for every API call, including denials and failed sign-ins, delivered through Kafka; searchable with the database session audit in OpenSearch, kept 7 years", "Built, tested"],
                 ["Audit of database access", "pgAudit per login: administrators everything; notebooks, dashboards and auditors every read; values never logged", "Built, tested"],
                 ["Integrity", "dbt tests, write-audit-publish, Provenance per batch, nightly reconciliation, FHIR validation", "Built, tested"],
                 ["Scanned documents", "Originals kept unchanged by their checksum; OCR text tagged as free text and masked; low-confidence pages reviewed by a person", "Built, tested"],
                 ["Encryption in transit", "Real-data mode: one TLS proxy (TLS 1.2+, HSTS) in front of every web service, all other ports closed; warehouse TLS in every mode; partner systems need a client certificate from the partner CA (mutual TLS)", "Built, tested"],
                 ["Encryption at rest", "Object storage encrypts backups, the archive and models; national IDs and member numbers encrypted in the warehouse (pgcrypto, key kept outside the database); encrypted server disks (set up with the server)", "Built, tested; disks with the server"],
                 ["Retention", "One policy table sets how long each kind of record is kept; enforced daily on audit tables, the raw archive (files removed from storage too) and backups; periods to be confirmed by the data protection officer", "Built, tested"],
                 ["Secrets", "OpenBao: secrets imported from .env and served from memory, rotation, 8-hour personal database logins for notebooks; national IDs sealed from landing", "Built, tested"],
                 ["Availability and recovery", "WAL archiving and nightly backups with a tested restore drill; a hot standby with a promotion drill; automatic failover, DR site and object lock in production", "Backups and standby built; failover manual"],
                 ["Monitoring and alerting", "13 Prometheus alerts (outages, stale pipeline or backup, audit or policy failures, break-glass, denial spikes), emailed by Alertmanager", "Built, tested"],
                 ["AI and ML", "De-identified, consent-filtered training data; notebooks on an isolated network; model approval recorded; prediction reads audited", "Built, tested; predictions stored and audited; drift checked weekly"]],
                [0.2, 0.58, 0.22], bold_first=True),
          P("These controls map to the HIPAA Security Rule, GDPR and most national health-data laws.", "small"),
          P("**Security checklist** (`docs/security-checklist.md`, 19 November 2026): 62 controls, each with its status, evidence "
            "and gate. 52 are done, 2 partial, 3 open and 5 need people or paperwork. Of the 14 that gate real patient data, "
            "eight are built into **real-data mode** (`compose.realdata.yml`, started with `scripts/realdata.sh`, whose "
            "pre-flight refuses dev secrets and plain addresses): one-time codes for every person, no test users or password "
            "grant, Keycloak-only tokens, TLS, database session audit, alert email and the image scan. Left: encrypted "
            "disks and hardening on the real server, and five process items (impact assessment and agreements, access "
            "review, incident response, staff training). Image upgrades cut the scan's critical findings from 87 to 25; the "
            "14 fixable ones left wait on newer releases or are accepted, each with a reason and a date. "
            "`scripts/security-check.sh` checks the automatable controls; "
            "`--realdata --live` checks a server.")]

# 11 AI and ML
story += H1("AI and ML (phase 2)")
story += [P("Phase 2 is built and tested on the synthetic data: a de-identified training zone in the lakehouse, a notebook "
            "workbench, experiment tracking and a model registry, and the first model. Data scientists never see identifiable "
            "data, and nothing they run can slow the API or dashboards.", "lead")]
story += H2("The ML zone: training data")
story += [P("dbt builds schema `ml` from the published tables after every 15-minute build, in its own run, so a "
            "failure there never blocks a publish. `ml.readmission_features` holds one row per eligible discharge with "
            "23 features and the 30-day readmission label; `ml.readmission_cohort_flow` counts each exclusion.")]
story += [table([["Rule", "How it is applied"],
                 ["De-identified", "Research IDs and stay keys instead of patient and encounter IDs; ages top-coded at 90; discharge month only; no names, contact details or free text"],
                 ["Consent", "Patients with an active refusal covering research (FHIR Consent, purpose HRESCH) are left out entirely, re-checked on every rebuild"],
                 ["Sensitivity", "Stays and patients with a confidentiality or sensitivity label are left out, as for the data_scientist role in the API; HIV, mental-health and termination-of-pregnancy codes are removed from every other stay"],
                 ["Point in time", "Each feature uses only data recorded by the moment of discharge; a label counts as complete only once 30 days of later admissions have arrived"],
                 ["Small cells", "Aggregate counts under 5 are suppressed in the cohort table and the model card"],
                 ["Checks", "16 data tests, including: no identifier columns, no refused or restricted patient, features in range"]],
                [0.18, 0.82], bold_first=True)]
story += [P("From 1,614 admissions: 80 excluded for refused research use, 263 for restricted labels, 362 deaths or transfers, "
            "fewer than 5 still in hospital. That leaves 908 discharges (641 patients); 881 have a complete label, 9.4% readmitted.", "small")]
story += H2("Workbench and isolation")
story += bullets([
    "**JupyterHub** (port 8888): one Unix account and home directory per user; Keycloak sign-in for the data_scientist role; idle notebooks stop after an hour.",
    "**Database access:** each person has their own login (`ml_<name>`, set up with `scripts/add-ml-user.sh`), a member of `hdw_ml`: reads only `ml` and `mart`, read-only, with a 5-minute statement limit; pgAudit records every read under the person's login. Each person also has their own MLflow user.",
    "**Own network:** notebooks reach the curated database (as hdw_ml), MLflow and Keycloak only. Kafka (identifiable change events), the API, OPA, object storage and the sources are unreachable, which was tested from a live notebook.",
    "**MLflow** (port 5000): experiments and the model registry. Metadata in the metadata database, artifacts in object storage under a key limited to one bucket; artifacts pass through the MLflow server, so notebooks hold no storage key. Usage telemetry is off.",
])
story += H2("First model: 30-day readmission risk")
story += [table([["Item", "Result (version 3, synthetic data)"],
                 ["Data", "Train Jan 2024 to Oct 2025 (577 stays); choose the model on Nov 2025 to Apr 2026 (179); test once on May to Oct 2026 (125)"],
                 ["Candidates", "Logistic regression (validation AUROC 0.45) and gradient boosting (0.61); gradient boosting chosen"],
                 ["Test window", "AUROC 0.42 (95% CI 0.22 to 0.64); average precision 0.17 against an 11.2% readmission rate; Brier score 0.106"],
                 ["Follow-up flag", "Riskiest 20% flagged; catches 29% of readmissions, 15% of flagged discharges readmitted"],
                 ["Fairness", "Measured by age band, sex and facility; every group has fewer than 10 readmissions, so AUROC is reported as too few to measure"],
                 ["Reproducible", "A re-run on the same data gave identical results; the run stores the training stay keys, data digest and code hash"]],
                [0.18, 0.82], bold_first=True)]
story += [P("Readmissions in the synthetic data are close to random, so chance-level accuracy is the expected result. It shows "
            "the pipeline, evaluation and model card work; real performance can only be measured on real data.")]
story += H2("Readmission risk for care")
story += [P("`POST /fhir/Encounter/{id}/$readmission-risk` scores a finished stay with the approved model and returns a FHIR "
            "RiskAssessment: the probability, high or low against the follow-up threshold, and the model version. The result "
            "is stored with the exact features used and can be read back as `GET /fhir/RiskAssessment`. Policy treats it as "
            "a read of that patient's record, and it is allowed only for care (TREAT or ETREAT). The features come from a "
            "view that shares its SQL with training and runs under the caller's row-level security; on the 908 training "
            "stays both give identical features. With no approved model the endpoint refuses; a dev-only setting lets it "
            "use the unapproved candidate, and every such result says it is not for care decisions.")]
story += H2("Drift and accuracy monitoring")
story += [P("An Evidently job compares the last 6 months of discharges with the model's training stays (drift of every "
            "feature and of the score) and with its test stays (accuracy overall and by age band, sex and facility, with "
            "small groups hidden). It logs both reports, a subgroup table and an alert flag to MLflow. First run on the "
            "synthetic data: 5 of 24 columns drifted, AUROC 0.43 against 0.42 at training, no alert. Airflow runs it every Monday "
            "(`hdw_ml_drift_weekly`); a run with an alert fails, so it shows in Airflow.")]
story += H2("Model approval")
story += [P("Training registers each version as `candidate` with approval status pending. A version is used only after a named "
            "person makes it `champion` with `approve.py`, which records who, when and why. It refuses versions that are not "
            "pending and versions trained on synthetic data, and both refusals were tested. MLflow has sign-in, and the "
            "separation is enforced: training signs in as `trainer` and registers candidates in `readmission_30d`; only "
            "`approver` can change `readmission_30d_production`, where an approved version is copied as `champion`. Eight "
            "permission checks pass, including the trainer being refused every change to the production model.")]
story += H2("Platform: pilot and after")
story += [table([["Need", "In the pilot", "After the pilot"],
                 ["Notebooks", "JupyterHub with personal logins (built)", "Same, with OpenBao issuing the database logins"],
                 ["Experiments and model registry", "MLflow (built)", "Same, behind Keycloak"],
                 ["Features", "dbt point-in-time feature tables (built)", "Feast, with online features from Valkey"],
                 ["Feature engineering", "pandas on the test server (built)", "Apache Spark"],
                 ["Model serving", "Policy-checked prediction endpoint in the Data API; results stored as FHIR RiskAssessment (built)", "KServe behind APISIX and OPA"],
                 ["Monitoring", "Evidently: drift and accuracy by patient subgroup (built; weekly in Airflow)", "Same, alerts routed to the model owner"]], [0.24, 0.43, 0.33], bold_first=True)]
story += bullets(["**Inpatient:** 30-day readmission risk at discharge (first model, built)", "**Claims:** denial risk before submission (second model)",
                  "**Outpatient:** no-show prediction · **Finance:** cash-flow forecast · **Procurement:** stock-out prediction"])

# 11b Phase 3
story += H1("Phase 3: exchange, research model and notes search")
story += [P("Phase 3 shares records with partner organisations, gives researchers the standard OMOP model, and lets care teams "
            "search clinical notes. Each reuses the controls already in place: the policy engine, consent, labels, row-level "
            "security and the audit log.", "lead")]
story += H2("FHIR exchange server")
story += [P("A HAPI FHIR 8.12 server holds the records each partner may receive, one partition per partner, named by its "
            "organisation. For every partner, a loader reads the Data API as that partner with purpose TREAT, so policy, consent, "
            "labels and row-level security decide what is copied, and every read is audited. Each partner signs in as its own "
            "Keycloak service client. Airflow runs it every hour: new consents add records, and a withdrawn consent or a new label "
            "removes them within the hour, purged from the server's history too. Partners read through APISIX at `/exchange/fhir` "
            "with a Keycloak token carrying the `partner` role; only GET is allowed, and the gateway sends each request to the "
            "partition of the organisation in the token, so a partner never reaches another's records. The server publishes no "
            "port of its own. `scripts/add-exchange-partner.sh` and `remove-exchange-partner.sh` onboard and offboard a partner. "
            "On the demo data it holds 2,632 records for the 94 patients who consented to sharing with ORG-HIE1.")]
story += H2("OMOP research model")
story += [P("Nine OMOP CDM 5.4 tables in schema `omop`, built with the ML zone after every publish and read by data scientists. "
            "On the demo data: 1,566 people, 5,214 visits, 5,486 conditions, 12,267 measurements, 4,827 drug exposures and 349 procedures.")]
story += [table([["Rule", "How"],
                 ["No identifiers", "Research IDs; OMOP IDs are hashes; visit IDs come from the keyed stay key"],
                 ["Dates hidden, intervals kept", "Every date of one patient moves by the same keyed offset of up to 183 days; age 90 and over shown as 90"],
                 ["Left out", "Patients who refused research; anything labelled or restricted; sensitive diagnosis codes; all free text"],
                 ["Codes", "ICD-10, LOINC and ATC kept as source values; mapped to standard concepts through the OMOP vocabularies "
                  "(schema `vocab`, loaded from the Athena download by `scripts/load-omop-vocab.sh`; mapping tested, vocabularies not yet loaded)"]],
                [0.28, 0.72], bold_first=True)]
story += H2("Search over clinical notes")
story += [P("`GET /api/v1/notes/search` searches discharge summaries, admission and visit notes, and report conclusions, ranked "
            "and with highlighted snippets (PostgreSQL full-text search). It is authorised as a FHIR DocumentReference search, so "
            "clinicians and partners can use it; row-level security limits results to the caller's facility, consent and labels. "
            "Roles whose access masks free text (coded, masked, de-identified) are refused, because matching on hidden text "
            "would reveal it. The same search is the standard FHIR `GET /fhir/DocumentReference?_content=...`, with each note "
            "readable by id as a DocumentReference; the four note kinds pass the HL7 validator with 0 errors.")]

# 12 Environments
story += H1("Environments and deployment")
story += [table([["Compose profile", "Services", "Measured memory"],
                 ["core", "PostgreSQL curated layer, migrations, Kafka, OPA, Valkey, Data API", "about 0.7 GB"],
                 ["pipeline", "Demo source database, Debezium Connect, dbt", "about 0.8 GB"],
                 ["identity", "Metadata PostgreSQL, Keycloak, APISIX", "about 0.7 GB"],
                 ["bi", "Superset", "about 1 GB"],
                 ["orchestration", "Airflow (standalone)", "about 0.9 GB"],
                 ["monitoring", "Prometheus, Grafana, postgres and Kafka exporters", "about 0.35 GB"],
                 ["ml", "MLflow, JupyterHub (plus one process per open notebook)", "about 0.55 GB; about 1 GB with a notebook open"],
                 ["exchange", "HAPI FHIR exchange server (its database on the metadata PostgreSQL)", "about 0.75 GB"],
                 ["tools (on demand)", "Restore drill, FHIR validation, model training", "about 0.8 GB while running"]],
                [0.18, 0.6, 0.22], bold_first=True)]
story += [P("Measured with the 16 phase 1 services running together: about 2.5 GB; the ML profile adds 0.55 to 1 GB. "
            "Every long-running service restarts by itself after a reboot.", "small")]
story += H2("Test server (recommended to start)")
story += [P("One 8 vCPU / 32 GB server with a 250 GB SSD runs every profile, plus the phase 2 ML workbench, with room to spare, for $400 per month. "
            "Use synthetic or de-identified data only until the production controls in section 10 are in place.")]
story += H2("Production topology")
story += bullets([
    "**Edge zone:** APISIX only. **Application zone:** Kubernetes (k3s or RKE2) with node pools for platform services, data services and ML.",
    "**Data zone:** PostgreSQL via CloudNativePG, with a synchronous replica and a replica cluster at a second site. Only the application zone can connect.",
    "**Kafka:** 3 brokers, replication factor 3, `min.insync.replicas=2`. **OPA:** a sidecar in each API pod.",
    "**Backups:** WAL archiving and base backups to object storage with object lock, and quarterly restore drills.",
])

# 13 Runbook
story += H1("Operations runbook")
story += [code("""# first time
scripts/init-env.sh                                              # random secrets into .env (never commit it)
docker compose --profile core --profile pipeline up -d           # start the core and the pipeline
scripts/register-connectors.sh                                   # create or update Kafka Connect connectors
docker compose --profile core --profile tools run --rm dbt build   # build, test, publish

# optional services
docker compose --profile core --profile identity up -d           # Keycloak :8080, APISIX :9080
docker compose --profile core --profile identity --profile bi up -d   # Superset :8088
COMPOSE_PROFILES=core,pipeline,ml docker compose up -d          # MLflow :5000, JupyterHub :8888

# ML (phase 2)
docker compose --profile core --profile tools run --rm dbt build --selector ml   # rebuild the ML zone now
COMPOSE_PROFILES=core,ml,ml-jobs docker compose run --rm ml-train                     # train and register
COMPOSE_PROFILES=core,ml,ml-jobs docker compose run --rm ml-train \
    python3 /srv/ml/readmission/approve.py --version N --approver "Name, role" --reason "..."
docker compose exec -T jupyterhub python3 - < ml/tests/e2e_workbench.py             # workbench end-to-end check

# tests
opa test policy/
docker compose run --rm -e TEST_ADMIN_DSN=postgresql://hdw_dbt:<pw>@warehouse:5432/hdw api python -m pytest -q tests

# operations
docker compose --profile core --profile tools run --rm restore-drill   # rebuild from backups, compare with live
docker compose --profile core --profile tools run --rm fhir-validate   # FHIR R4 conformance of API output
docker exec hdw-archiver-1 python verify.py                            # raw archive contents
docker exec hdw-airflow-1 airflow dags trigger hdw_warehouse_build     # run the pipeline now
# Grafana: http://localhost:3000 (HDW Operations)   Prometheus: http://localhost:9090/alerts

# stop everything (data volumes are kept)
docker compose --profile core --profile pipeline --profile identity --profile bi down""")]
story += H2("Troubleshooting")
story += [table([["Symptom", "Likely cause", "Fix"],
                 ["API returns 503", "Policy engine or Kafka is down; the API fails closed", "Check `docker compose ps`; restart opa or kafka"],
                 ["API returns no rows for a role that should see data", "Session context missing, wrong purpose, or facility filter", "Check the 403 reasons and the token's facility and clearance claims"],
                 ["New source tables don't appear in staging", "The sink's topic list refreshes every 30 seconds", "Wait 30 seconds, or re-run register-connectors.sh"],
                 ["dbt logs PUBLISH SKIPPED", "A data test failed; live tables were left unchanged", "Read the failing test, fix the source data or mapping, re-run"],
                 ["Docker Desktop crashes", "Its VM has too little memory", "Use the native Docker engine (DOCKER_CONTEXT=default) or a 32 GB machine"],
                 ["Login loop in Superset", "Keycloak not reachable at the public URL", "Check HDW_KEYCLOAK_PUBLIC_URL and the superset client redirect URI"],
                 ["PipelineStale alert", "No publish for 30 minutes: Airflow stopped, or a data test is failing", "Check Airflow run logs and dbt output for PUBLISH SKIPPED"],
                 ["BackupStale alert", "The nightly backup failed or the backup service stopped", "docker logs hdw-backup-1; check object storage is healthy"],
                 ["BreakGlassUsed alert", "A clinician overrode a consent denial", "Compliance reviews the audit events for that patient within one working day"],
                 ["Notebook hangs loading a model", "The client tried to download straight from object storage, which the ML network blocks", "Keep MLFLOW_ENABLE_PROXY_MULTIPART_DOWNLOAD=false (set in compose/ml.yml and JupyterHub)"],
                 ["ml_features task fails in Airflow", "An ML-zone data test failed; the main publish is unaffected", "Read the failing test in the task log; fix the model in pipeline/dbt/models/ml"],
                 ["approve.py refuses a version", "The version is not pending, or was trained on synthetic data", "Retrain on real data; approve only the newest pending version"]],
                [0.27, 0.38, 0.35], bold_first=True)]

# 14 Testing
story += H1("Testing and results")
story += [table([["Suite", "Tests", "Covers", "Result"],
                 ["OPA policy tests", "118", "Every role, purpose, scope form, consent, break-glass, labels, masks, malformed input, the new domains", "All pass"],
                 ["dbt data tests", "319", "Keys, foreign keys across domains, allowed values, code sets, mart grain; every itemised invoice adds up to its total", "All pass"],
                 ["Whiteboard data, end to end", "5", "Labelled HIV tests and antiretrovirals hidden without the label and shown with it; finance sees charges but not lab rows; claims officers see approvers, finance analysts do not; operations closed to claims officers", "All pass"],
                 ["API unit tests", "10", "Masking, FHIR mapping, de-identification, date search, fail-closed context, which tokens each mode accepts", "All pass"],
                 ["API integration tests", "29", "All roles end to end, consent and break-glass audit, paging, injection, catalogue, database fail-closed, every new FHIR type, HIV labels on tests and medicines, KPI areas, notes search", "All pass"],
                 ["Pipeline change test", "3", "Insert, update and delete in the source reach the lakehouse", "All pass"],
                 ["Publish safety test", "1", "One bad row blocks the whole publish; the next clean run publishes", "Pass"],
                 ["Gateway test", "4", "Keycloak token accepted; no token and forged token rejected; public metadata", "All pass"],
                 ["Restore drill", "8", "Rebuild from base backup and WAL; row counts match live, including a change 17 s after the backup", "Pass"],
                 ["Raw archive check", "1", "58,076 events archived = 58,078 Kafka messages minus 2 deletion markers", "Pass"],
                 ["FHIR validation", "800", "17 resource types, identified and de-identified, against base R4 and its vital-sign profiles; a broken resource is rejected", "0 errors"],
                 ["Alert rule tests", "9", "promtool unit tests for staleness, break-glass, audit failures, error rate, lag, denials", "All pass"],
                 ["Airflow runs", "4 DAGs", "15-minute build publishes, then rebuilds the ML zone; nightly reconciliation 6 of 6 checks pass; hourly exchange refresh; weekly drift report", "All pass"],
                 ["Security check", "36", "30 checks of the repository, compose files, real-data configuration, realm, disks and settings; 6 live probes of every entry point (`--realdata --live` probes the HTTPS ones)", "0 FAIL on the laptop"],
                 ["Real-data realm hardening", "5", "On a copy of the realm: one-time code demanded after the right password; test users deleted and never re-created; password grant refused; service client still works; a second run changes nothing", "All pass"],
                 ["TLS", "5", "Gateway and Keycloak over TLS, certificate verified against the CA; untrusted certificate and TLS 1.1 refused; HSTS; warehouse connections from the API use TLS", "All pass"],
                 ["Image scan (Trivy)", "29 images", "After the upgrades: 25 critical (from 87) and 1,419 high (from 2,400); every fixable critical left has a reason and a date in the checklist", "Findings open, each explained"],
                 ["Regression after the upgrades", "11 suites", "Policy, data, ML and OMOP, API, FHIR validation, restore drill from the upgraded object storage, gateway, exchange, Superset charts, alert rules and Grafana, Airflow jobs", "All pass"],
                 ["pgAudit and alert email", "2", "A read through the notebook login is in the audit log with login, application and table; a test alert arrives by email", "All pass"],
                 ["ML zone data tests", "16", "No identifier columns; no refused or restricted patient; keys, labels and features in range", "All pass"],
                 ["OMOP data tests", "37", "Keys and links between OMOP tables; no refused, restricted or labelled patient; no identifiers, free text or sensitive codes; dates shifted, the same shift within a patient", "All pass"],
                 ["Exchange server", "6", "Partner reads the consented records through the gateway; clinician refused; writes and deletes refused; a record the partner may not see is removed on the next load; hourly Airflow refresh", "All pass"],
                 ["Change capture (cdc-check.sh)", "3", "On Kafka 4.4: a test row's insert, update and delete each reach staging within about 2 seconds, and the raw archive records all three", "All pass"],
                 ["Exchange partners", "5", "Second test partner: none of the first's patients, 404 by id, 403 on its partition; shared reference data in both; offboarding purged and deleted its partition and Keycloak client", "All pass"],
                 ["Sealing at landing", "4", "Staging and the archive hold no plain national ID; a source change lands sealed; dbt opens each once (9 ms) and rewrites no row", "All pass"],
                 ["Bulk export", "4", "Partner's export equals what it can search; data scientist's de-identified; clinician and other requesters refused; cancel deletes it", "All pass"],
                 ["Mutual TLS", "6", "Own certificate 200; none, revoked, another organisation's, partner token on the main port, forged headers: refused", "All pass"],
                 ["Standby and drill", "3", "Streaming with no lag; a change on the standby in 0.9 s; a promoted copy writable with all patients in 0.4 s", "All pass"],
                 ["OCR", "5", "Clean scan 85%, fax 13% to review then corrected, PDF 94%; original kept byte for byte; text only where free text is visible; 6 resources valid FHIR", "All pass"],
                 ["Audit search", "4", "API events and pgAudit lines searchable by an auditor (text, login, outcome); other roles refused", "All pass"],
                 ["OpenBao", "4", "Initialised and unsealed with 2 of 3 shares; secrets served from memory; a rotated password works; notebook got an 8-hour login v-scientist-…, dropped on revoke", "All pass"],
                 ["Warehouse metrics on sql_exporter", "7", "All six hdw_* metric families and pg_up present in Prometheus with the same names; alert rule tests pass", "All pass"],
                 ["Keycloak sync", "2 runs", "Added 14 scopes, the JupyterHub and exchange clients to the existing realm; a second run changed nothing", "Pass"],
                 ["JupyterHub Keycloak sign-in", "3", "Data scientist in, data engineer in as admin, clinician refused", "All pass"],
                 ["MLflow permissions", "8", "Anonymous refused; scientist reads and runs own experiments; trainer refused every change to the production model", "All pass"],
                 ["Column encryption", "6", "All 2,000 national IDs and 1,430 member numbers encrypted and decrypt to the original; a wrong key fails loudly; no key reads NULL; a rebuild rewrites no row; clinician sees the national ID through the API, data scientist does not", "All pass"],
                 ["Retention", "5", "Old access-log months and old pipeline runs deleted, a missing future month created (test transaction, rolled back); archive: rows older than the period deleted and their files gone from storage (scratch table); backups pruned to the policy window", "All pass"],
                 ["Per-person workbench logins", "4", "Notebook runs as its own warehouse login and MLflow user, reads audited under that login; a person without logins gets no server; offboarding drops both logins", "All pass"],
                 ["OMOP vocabulary mapping", "1", "Local test concepts: ICD-10 mapped through Maps to, LOINC and units directly, ATC as source concept; loader read Athena-format files", "Pass"],
                 ["Superset charts", "41", "Every chart's query, as the read-only BI login", "All return data"],
                 ["Workbench end to end", "1", "Sign-in, example notebook in a real kernel, 5 identifiable schemas refused, 7 services unreachable", "Pass"],
                 ["Model training", "2 runs", "Same data and settings give identical results; model reloads from the registry and scores", "Pass"],
                 ["Approval refusals", "2", "Superseded version and synthetic-data version both refused", "All pass"],
                 ["Recovery after reboot", "1", "All services back; connectors, backup, WAL archiving and the next pipeline run recover", "Pass"]],
                [0.2, 0.08, 0.57, 0.15], bold_first=True)]
story += H2("Defects found and fixed")
story += [table([["Defect", "Effect", "Fix"],
                 ["Consent rule compared the consent table's column with itself", "One deny-all consent hid every patient's data (failed safe; nothing leaked)", "Qualified the column with its table name; re-tested"],
                 ["Rates computed from suppressed counts", "Dashboard showed a 1.1% denial rate against a true 9.4%", "Rates calculated from true counts, hidden below 5, averaged by volume"],
                 ["Partners could read cross-organisation aggregates", "Payers could see totals covering other payers", "New policy rule and test: own and consent levels get no aggregates"],
                 ["Publish failed on a table without a load-time column", "No data published", "Publish macro only sets load time where the column exists"],
                 ["Monitoring login could read audit rows", "Patient IDs visible to the metrics exporter", "Count-only functions; SELECT on audit rows revoked"],
                 ["ML login could read every identifiable table", "hdw_ml saw all patient data, including refused consents", "Access withdrawn; hdw_ml reads only ml and mart (migration 013)"],
                 ["Core services had no restart policy", "After a reboot the database, Kafka and API stayed down", "restart: unless-stopped on every long-running service; tested by a real reboot"],
                 ["MLflow kept restarting", "Background job workers exceeded its memory limit", "Job execution off; password moved out of the process list; telemetry off"]],
                [0.3, 0.35, 0.35], bold_first=True)]

# 15 Costs
story += H1("Costs")
story += [P("Servers cost **$400 per month**. No software licences are needed.", "lead")]
story += H2("Testing and the pilot")
story += [table([["Item", "What it covers", "Cost"],
                 ["Servers", "One cloud server: 8 vCPU, 32 GB RAM, 250 GB SSD, plus object storage for backups and the raw lake. "
                  "It runs every service, including the ML workbench.", "$400 per month"],
                 ["3-week pilot", "Runs on the same server; three weeks fit within one month of server time", "$400"],
                 ["Software licences", "Every component is open source", "$0"]],
                [0.2, 0.6, 0.2], bold_first=True, right=(2,))]
story += H2("Production estimate, for comparison")
story += [table([["Scenario (cloud)", "One-time", "Per month", "Per year", "Three-year total"],
                 ["PostgreSQL, phases 1 and 2, 16-core database servers", "$17,250", "$12,810", "$153,720", "$478,410"],
                 ["PostgreSQL, phase 1 only, 8-core database servers", "$11,500", "$9,384", "$112,604", "$349,312"],
                 ["SQL Server Enterprise, phases 1 and 2 (rejected)", "$17,250", "$20,055", "$240,664", "$739,242"]],
                [0.4, 0.13, 0.13, 0.14, 0.2], bold_first=True, right=(1, 2, 3, 4)),
          P("Servers (3 database servers across two regions, Kubernetes node pools, an ML pool), 20 TB of object storage, network, "
            "a dev and test environment, licences, a yearly security test and audit, and training, with 15% contingency on "
            "one-time costs. Staff costs are not included.", "small")]

# 16 Roadmap
story += H1("Plan: a 3-week pilot running phases 1 and 2 in parallel")
story += [P("The pilot runs both phases at once for 3 weeks (15 working days) on one test server and ends in a demo and a go "
            "or no-go review. It fits because the phase 1 core is already built and tested.", "lead")]
story += [table([["When", "Stream A: phase 1, platform and data", "Stream B: phase 2, ML and governance"],
                 ["By day 2", "A 32 GB test server, access to one source system and a compliance contact in place", ""],
                 ["Week 1 (days 1–5)", "All services on the test server; backups (WAL and nightly base) to object storage; Airflow running the 15-minute build and nightly reconciliation",
                  "JupyterHub and MLflow; de-identified ML schema with research IDs, consent filtering and point-in-time features"],
                 ["Week 2 (days 6–10)", "One real source by CDC or JDBC polling; raw events archived to Iceberg; FHIR validation of Patient and Encounter",
                  "Readmission model version 1 trained and registered; accuracy by age, sex and facility; model card drafted"],
                 ["End of week 2", "First real source flowing", "Real de-identified data feeds the ML tables; model retrained"],
                 ["Week 3 (days 11–15)", "Monitoring and alerts in Grafana; restore drill; security checklist; runbooks; team trained",
                  "Policy-checked prediction endpoint; results stored as FHIR RiskAssessment; drift report with Evidently"],
                 ["Day 15", "Demo and pilot review: go or no-go for production", ""]],
                [0.17, 0.43, 0.4], bold_first=True)]
story += [P("**Status, 7 November 2026:** every Stream A item is built and tested on the laptop except connecting a real "
            "source (waiting for access) and the security checklist. Stream B weeks 1 and 2 are built and tested on synthetic "
            "data: ML schema, JupyterHub, MLflow, readmission model with accuracy by group and a model card. Then in Stream B "
            "(built 17 November): the prediction endpoint, FHIR RiskAssessment and the Evidently drift report; next, retraining on real data. "
            "**17 November 2026:** Stream B week 3 is built: the policy-checked prediction endpoint with results stored as FHIR "
            "RiskAssessment, and the Evidently drift and accuracy report. Also hardening: Keycloak kept in step with the realm file, JupyterHub sign-in through "
            "Keycloak tested, MLflow sign-in with separate trainer and approver, the exchange loader on its own Keycloak "
            "client, OMOP vocabulary loading, and FHIR `_content` search over notes. "
            "**16 November 2026:** phase 3 is built (FHIR exchange server, OMOP research model, notes search), with four more "
            "Superset dashboards. The data map from the planning whiteboard is built in four stages: costs and "
            "insurance, investigations and theatre, pharmacy, and operations. "
            "**19 November 2026:** the Afya ID (one patient identifier, lookup by any number, records viewer and review "
            "queue, the Afya app's sign-in client and guide); Apache NiFi for sources that cannot stream changes "
            "(polling with a nightly full read, into staging and the raw archive); Kubernetes manifests for the core "
            "(CloudNativePG, Strimzi, Keycloak operator, secrets from OpenBao), schema-checked but not yet installed.")]
story += H2("Moved after the pilot to fit 3 weeks")
story += bullets(["Installing on Kubernetes, automatic failover and a second site", "Further sources", "OpenMetadata",
                  "Feast, Spark and KServe (the pilot uses dbt feature tables, pandas and a prediction endpoint in the API)",
                  "The claim-denial model"])

# 17 Decisions made and risks
story += H1("Decisions made and risks")
story += [table([["Decision", "Choice (6 Nov 2026)"],
                 ["Database", "PostgreSQL 18 with CloudNativePG"], ["FHIR profiles", "Base R4; national implementation guide where one exists"],
                 ["Freshness", "Change-data-capture where allowed; hourly to nightly elsewhere"], ["Phasing", "Phases 1 and 2 in parallel, as a 3-week pilot"],
                 ["First ML use cases", "Readmission risk; claim denial risk"], ["Test hosting", "One server running Docker Compose"],
                 ["ML zone rules (7 Nov 2026)", "Restricted stays excluded as features and as readmissions; sensitive codes removed from every stay"],
                 ["Model approval (7 Nov 2026)", "A named person approves each version; synthetic-data models are never approved"]],
                [0.3, 0.7], bold_first=True)]
story += H2("Risks")
story += [table([["Risk", "Mitigation"],
                 ["Real patient data reaches test servers too early", "Synthetic or de-identified data only until section 10 controls are signed off"],
                 ["A vendor refuses change-data-capture", "Apache NiFi polling with an overlap window, plus nightly reconciliation"],
                 ["Three weeks is tight; the critical path is outside the team", "Request the test server, source access and a compliance contact on day 1; if source access slips, week 2 runs on synthetic data"],
                 ["Small hospitals produce many cells under 5", "Coarser marts (quarter, region) where needed"],
                 ["OCR misreads a name, identifier or amount", "Confidence threshold per page; unclear pages and inexact patient matches go to a person; the original scan is always kept"]],
                [0.4, 0.6], bold_first=True)]

# Appendix A: data dictionary
story += [PageBreak()]
story += H1("Appendix A: Data dictionary")
story += [P("Generated from the live catalogue. **Bold** columns form the key; tags in brackets are the PII tags that drive "
            "masking. RLS means the table has a row-level security policy for the API's login.")]
for sch in ["core", "clinical_inpatient", "clinical_outpatient", "diagnostics", "pharmacy", "claims", "finance", "sales", "procurement", "operations", "mart"]:
    rows = [["Table", "Columns", "Links to · RLS"]]
    for d in [x for x in dd if x["domain"] == sch]:
        cols = []
        for c in d["cols"] or []:
            name = f"**{c['c']}**" if c["c"] in (d["key_columns"] or []) else c["c"]
            cols.append(name + (f" [{c['pii']}]" if c["pii"] else ""))
        links = ", ".join(sorted(f.split(".", 1)[1] if f.startswith(sch + ".") else f for f in (d["fks"] or []))) or "—"
        rows.append([d["dataset"].split(".", 1)[1], ", ".join(cols), f"{links} · {'RLS' if d['rls'] else 'no RLS'}"])
    story += [KeepTogether([Paragraph(escape(sch), S["h2"]), table(rows, [0.2, 0.55, 0.25], bold_first=True, size=7)])]

# Appendix B: role matrix
story += H1("Appendix B: Role access matrix")
story += [P("From `policy/hdw/data.json`, the source of truth that ships in the OPA policy bundle. A blank cell means no access.")]
doms = ["core", "clinical_inpatient", "clinical_outpatient", "diagnostics", "pharmacy", "claims", "finance", "sales", "procurement", "operations", "audit"]
short = {"core": "core", "clinical_inpatient": "inpt", "clinical_outpatient": "outpt", "claims": "claims", "finance": "fin",
         "sales": "sales", "procurement": "proc", "audit": "audit", "diagnostics": "diag", "pharmacy": "pharm", "operations": "ops"}
abbr = {"full": "full", "care_team": "care", "own": "own", "consent": "cons", "coded": "coded", "masked": "mask",
        "deidentified": "de-id", "aggregate": "agg", "none": ""}
mrows = [["Role", "Purposes"] + [short[d] for d in doms]]
for r, v in roles.items():
    mrows.append([r.replace("_", " "), ", ".join(v["purposes"])] + [abbr.get(v["levels"].get(d, ""), "") for d in doms])
story += [table(mrows, [0.14, 0.12] + [0.74 / len(doms)] * len(doms), bold_first=True, size=6, pad=3, upper=False),
          P("Columns: core, clinical inpatient, clinical outpatient, diagnostics, pharmacy, claims, finance, sales, procurement, operations, audit log. "
            "Levels: care = care team, cons = consent, mask = masked, de-id = de-identified, agg = aggregate (see section 6).", "small")]

# Appendix C: configuration
story += H1("Appendix C: Configuration")
story += [table([["Variable", "Used by", "Purpose"],
                 ["WAREHOUSE_SUPERUSER_PASSWORD", "warehouse, migrate", "PostgreSQL superuser (migrations only)"],
                 ["HDW_LOADER / API / BI / ML / AUDITOR / DBT_PASSWORD", "migrate, services", "Logins for each service role"],
                 ["HDW_RESEARCH_KEY", "migrate", "Key for research IDs; set once, never changed"],
                 ["DEBEZIUM_PASSWORD", "source, connect", "Change-data-capture login on the source"],
                 ["DEV_JWT_SECRET", "api", "Signs local test tokens (AUTH_MODE=dev only)"],
                 ["HDW_AUTH_MODE", "api", "dev or oidc; production uses oidc (Keycloak tokens only)"],
                 ["HDW_KEYCLOAK_PUBLIC_URL", "api, superset, keycloak", "Public issuer URL for tokens"],
                 ["KEYCLOAK_*, SUPERSET_*, AIRFLOW_*", "identity, bi, orchestration", "Admin, database and OAuth secrets for those services"],
                 ["MLFLOW_DB_PASSWORD, HDW_S3_MLFLOW_*", "mlflow", "MLflow's metadata database login and its bucket-limited storage key"],
                 ["JUPYTERHUB_DEV_PASSWORD, JUPYTERHUB_OAUTH_CLIENT_SECRET", "jupyterhub", "Dev sign-in password; Keycloak client secret for oidc mode"],
                 ["HAPI_DB_PASSWORD, HDW_EXCHANGE_PARTNER_ORG", "fhir-exchange, exchange-load", "Exchange server's database login; the partner whose view is copied"],
                 ["HDW_EXCHANGE_CLIENT_SECRET", "keycloak, exchange-load, airflow", "Secret of the exchange loader's Keycloak service client"],
                 ["MLFLOW_ADMIN / TRAINER / APPROVER / API / MONITOR_PASSWORD, MLFLOW_SECRET_KEY", "mlflow, ml jobs, api", "MLflow sign-in: one login per service role; the key signs sessions. Each data scientist's own logins are not in .env (scripts/add-ml-user.sh)"],
                 ["HDW_COLUMN_KEY", "migrate, dbt, api, airflow", "Encrypts national IDs and member numbers in the warehouse, and unlocks the key pair that seals them in staging; never stored in the database"],
                 ["HDW_REPLICATOR_PASSWORD, HDW_OCR_PASSWORD, HDW_S3_OCR_*", "replica, ocr", "The standby's replication login; the OCR worker's database login and its storage key (bucket hdw-documents only)"],
                 ["OPENSEARCH_ADMIN / SHIPPER / AUDITOR_PASSWORD", "audit-search, api", "OpenSearch users: set-up, Fluent Bit (write), the API's audit search (read)"],
                 ["HDW_BAO_HUB_ROLE_ID, HDW_BAO_HUB_SECRET_ID", "jupyterhub", "JupyterHub's AppRole in OpenBao, for personal database logins (scripts/bao.sh writes them)"],
                 ["HDW_JUPYTERHUB_AUTH_MODE", "jupyterhub", "dev (one local account) or oidc (Keycloak); defaults to HDW_AUTH_MODE"],
                 ["HDW_PUBLIC_HOST, HDW_KEYCLOAK_PUBLIC_URL", "real-data mode", "The server's name (as in its certificate) and Keycloak's HTTPS address"],
                 ["HDW_ALERT_SMTP, HDW_ALERT_EMAIL_FROM / TO, HDW_ALERT_SMTP_USER / PASSWORD", "alertmanager", "Where alert emails go; real-data mode requires a real mail server"]],
                [0.4, 0.22, 0.38], bold_first=True),
          P("All values are generated by `scripts/init-env.sh` into `.env`, which is never committed. With OpenBao (`scripts/bao.sh`), they are imported into it and served from it, and `.env` can be removed from a server.", "small")]

# Appendix D: glossary
story += H1("Appendix D: Glossary")
gloss = [("CDC", "Change data capture: reading inserts, updates and deletes from a database's change log."),
         ("Consent (FHIR)", "A patient's recorded permission or refusal for a use of their data."),
         ("De-identified", "Direct identifiers removed so a record cannot reasonably be linked to a person."),
         ("dbt", "Data build tool: builds and tests tables from SQL."),
         ("Break-glass", "Emergency override of a consent restriction; granted, alerted and reviewed."),
         ("FHIR R4", "Release 4 of HL7's standard for exchanging health data through web APIs."),
         ("KPI", "Key performance indicator."), ("Lakehouse", "Raw data kept in open table formats on object storage (here Apache Iceberg), with curated, governed tables served for queries (here PostgreSQL)."),
         ("OCR", "Optical character recognition: turning scanned or photographed documents into machine-readable text."),
         ("Mart", "Tables or views shaped for dashboards; here, de-identified monthly aggregates."),
         ("OPA", "Open Policy Agent: the policy engine that makes access decisions from rules written as code (Rego)."),
         ("PHI / PII", "Protected health information / personally identifiable information."),
         ("Purpose of use", "Declared reason for a request: TREAT, HPAYMT, HOPERAT, HRESCH or ETREAT."),
         ("Research ID", "A keyed hash of the patient ID that links records without revealing who they belong to."),
         ("RLS", "Row-level security: a database filter that decides which rows a session may see."),
         ("Security label", "Tag on a record marking confidentiality (N, R, V) or sensitivity (for example HIV, PSY, ETH)."),
         ("SMART scope", "A permission inside a token, such as user/Encounter.rs (read and search encounters)."),
         ("WAL", "Write-ahead log: PostgreSQL's record of every change, used for replication, backups and CDC."),
         ("Write-audit-publish", "Build and test data out of sight, then publish it in one step only if every test passes."),
         ("AUROC", "Area under the ROC curve: how well a model ranks cases above non-cases; 0.5 is chance, 1.0 perfect."),
         ("Calibration", "Whether predicted risks match observed rates, for example 10% predicted means about 10% happen."),
         ("Model card", "A short document stating a model's intended use, data, accuracy by group, limits and approval."),
         ("Point in time", "Using only data that was known at the moment of the prediction, so training matches real use."),
         ("Stay key", "A keyed hash of an encounter ID, used in the ML zone instead of the real ID."),
         ("LIS", "Laboratory information system: where lab orders, results and reports are recorded."),
         ("LOINC", "Logical Observation Identifiers Names and Codes: standard codes for lab tests and clinical measurements."),
         ("ATC code", "Anatomical Therapeutic Chemical code: the WHO classification of medicines by what they act on."),
         ("INN", "International Nonproprietary Name: the generic name of an active ingredient, such as amoxicillin."),
         ("Pre-authorisation", "An insurer's approval, before treatment, of what it will pay and for what."),
         ("Bed occupancy", "Patient-days in a period divided by the bed-days available.")]
story += [table([["Term", "Meaning"]] + [list(g) for g in gloss], [0.22, 0.78], bold_first=True, size=7.4)]
story += [Spacer(1, 6), P("The full glossary (about 170 terms) is on the architecture page.", "small")]

doc = Doc(OUT)
doc.multiBuild(keep_with_headings(story))
print(f"wrote {OUT.relative_to(ROOT)}")
