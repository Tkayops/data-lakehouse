"""SIMBIS loader (migrations 032–033): copies tables from a restored SIMBIS MariaDB into the warehouse's staging
area. From there mpi.sync() assigns Afya IDs and dbt publishes core.patient, core.encounter and the rest.

  - Streams each source table from MariaDB (server-side cursor, so a large table does not fill memory).
  - Cleans each row into the staging columns (trims, empty -> NULL, zero dates -> NULL); the warehouse's sealing
    trigger (migration 024) encrypts national_id and member_no on write, so the loader holds no key and seals nothing.
  - Upserts by the table's key, so it is safe to re-run; only changed rows differ.
  - Logs counts only: no name, number or any patient value is ever printed.

Adding a table = adding an entry to JOBS (its source query, target columns, key and row mapping).
Connections come from the environment (compose/simbis.yml). The MariaDB login should be read-only in production.

    python loader.py                     load every table (slice order)
    python loader.py --table patients    load one (patients | visits)
    python loader.py --since 2026-09-01  only rows changed on/after this date
"""
import argparse
import datetime as dt
import decimal
import os
import sys

import pymysql
import pymysql.cursors
import psycopg

BATCH = int(os.environ.get("SIMBIS_BATCH", "1000"))


def nz(value):
    """A trimmed, non-empty string, or None."""
    if value is None:
        return None
    s = str(value).strip()
    return s or None


def as_date(value):
    """A date, or None for NULL / MariaDB's all-zero date."""
    if isinstance(value, dt.date):
        return value
    s = nz(value)
    if not s or s.startswith("0000-00-00"):
        return None
    try:
        return dt.date.fromisoformat(s[:10])
    except ValueError:
        return None


def as_ts(*values):
    """The first value that is a datetime, else None."""
    for v in values:
        if isinstance(v, dt.datetime):
            return v
    return None


def as_num(value):
    """A number for a numeric staging column, or None. MySQL DECIMAL comes back from PyMySQL as a Decimal."""
    if isinstance(value, (int, float, decimal.Decimal)):
        return value
    s = nz(value)
    try:
        return decimal.Decimal(s) if s is not None else None
    except (decimal.InvalidOperation, TypeError):
        return None


def time_offset(value):
    """A MySQL TIME as a timedelta from midnight. PyMySQL may give a timedelta, a time, or an 'HH:MM:SS' string."""
    if isinstance(value, dt.timedelta):
        return value
    if isinstance(value, dt.time):
        return dt.timedelta(hours=value.hour, minutes=value.minute, seconds=value.second)
    s = nz(value)
    if s:
        try:
            h, m, *rest = s.split(":")
            return dt.timedelta(hours=int(h), minutes=int(m), seconds=int(rest[0]) if rest else 0)
        except (ValueError, IndexError):
            pass
    return dt.timedelta()


def map_customer(r):
    """One master_customer row -> staging.simbis_master_customer tuple (slice 1)."""
    code = nz(r["customercode"])
    if not code:
        return None
    address = " ".join(p for p in (nz(r["address1"]), nz(r["address2"])) if p) or None
    return (
        code,
        nz(r["customername"]) or "", nz(r["customermiddlename"]) or "", nz(r["customerlastname"]) or "",
        nz(r["gender"]) or "", as_date(r["dateofbirth"]),
        nz(r["nationalidnumber"]),                       # sealed on write
        nz(r["mobilenumber"]) or nz(r["phonenumber1"]), nz(r["emailid1"]), address,
        nz(r["city"]) or nz(r["area"]), nz(r["maritalstatus"]), nz(r["bloodgroup"]),
        nz(r["tpacompany"]) or nz(r["insuranceplan"]),   # payer
        nz(r["insuranceid"]),                            # member number, sealed on write
        as_date(r["registrationdate"]),
        as_ts(r["dateposted"]) or dt.datetime.now(dt.timezone.utc),
    )


def map_visit(r):
    """One master_visitentry row -> staging.simbis_master_visitentry tuple (slice 2). started_at = consultation
    date+time where present, else the registration date; that also stands in for a last-changed time."""
    visitcode = nz(r["visitcode"])
    code = nz(r["patientcode"])
    if not visitcode or not code:
        return None
    started = as_ts(r["consultationdate"])
    if started is None and isinstance(r["consultationdate"], dt.date):
        started = dt.datetime.combine(r["consultationdate"], dt.time()) + time_offset(r["consultationtime"])
    reg = as_date(r["registrationdate"])
    updated = started or (dt.datetime.combine(reg, dt.time()) if reg else dt.datetime.now(dt.timezone.utc))
    return (
        visitcode, code,
        nz(r["departmentname"]) or nz(r["department"]),
        nz(r["consultingdoctorcode"]),
        started, reg,
        nz(r["paymentstatus"]) or nz(r["recordstatus"]),
        nz(r["consultationremarks"]),
        nz(r["referredby"]),
        nz(r["age"]), nz(r["gender"]), nz(r["locationcode"]),
        updated,
    )


def map_location(r):
    code = nz(r["locationcode"])
    if not code:
        return None
    beds = r["operational_beds"]
    try:
        beds = int(beds) if nz(beds) is not None else None
    except (TypeError, ValueError):
        beds = None
    return (code, nz(r["locationname"]), beds, nz(r["status"]), as_ts(r["timestamp"]) or dt.datetime.now(dt.timezone.utc))


def map_doctor(r):
    code = nz(r["doctorcode"])
    if not code:
        return None
    return (code, nz(r["doctorname"]), nz(r["specialty"]), nz(r["department"]), nz(r["locationcode"]),
            nz(r["status"]), as_ts(r["dateposted"]) or dt.datetime.now(dt.timezone.utc))


def map_payer(kind):
    def m(r):
        name = nz(r["name"])
        if not name:
            return None
        return (f"{kind}:{name}", kind, name, as_ts(r["recorddate"]) or dt.datetime.now(dt.timezone.utc))
    return m


def map_product(product_type):
    def m(r):
        code = nz(r["itemcode"])
        if not code:
            return None
        price = r["rateperunit"]
        return (f"{product_type}:{code}", product_type, code, nz(r["itemname"]), nz(r["categoryname"]),
                nz(r["unit"]), as_num(price),
                nz(r.get("genericname")), nz(r.get("manufacturername")), nz(r.get("formula")),
                as_ts(r["updatetime"]) or dt.datetime.now(dt.timezone.utc))
    return m



def as_int(value):
    v = nz(value)
    try:
        return int(float(v)) if v is not None else None
    except (TypeError, ValueError):
        return None


def ts_from(d, t):
    """A timestamp from a date column + a MySQL TIME column."""
    if isinstance(d, dt.datetime):
        return d
    if isinstance(d, dt.date):
        return dt.datetime.combine(d, dt.time()) + time_offset(t)
    return None


def map_ipvisit(r):
    code = nz(r["visitcode"])
    if not code or not nz(r["patientcode"]):
        return None
    return (code, nz(r["patientcode"]), nz(r["department"]), nz(r["consultingdoctorcode"]),
            ts_from(r["consultationdate"], r["consultationtime"]), as_date(r["registrationdate"]),
            nz(r["visittype"]), nz(r["recordstatus"]), nz(r["admissionnotes"]), nz(r["locationcode"]),
            as_ts(r["consultationdate"]) or dt.datetime.now(dt.timezone.utc))


def map_discharge(r):
    key = nz(r["patientvisitcode"])
    if not key:
        return None
    return (key, nz(r["wardnumber"]), nz(r["bednumber"]), as_date(r["admissiondate"]), as_date(r["dischargedate"]),
            nz(r["history_finding"]), nz(r["rx_medication"]), None, as_date(r["returndate"]), None,
            as_ts(r["updatetime"]) or dt.datetime.now(dt.timezone.utc))


def map_consult_icd(r):
    if not nz(r["patientvisitcode"]):
        return None
    return (str(r["auto_number"]), nz(r["patientvisitcode"]), nz(r["primaryicdcode"]), nz(r["secicdcode"]),
            ts_from(r["consultationdate"], r["consultationtime"]), dt.datetime.now(dt.timezone.utc))


def map_discharge_icd(r):
    if not nz(r["patientvisitcode"]):
        return None
    return (str(r["auto_number"]), nz(r["patientvisitcode"]), nz(r["primaryicdcode"]), nz(r["secicdcode"]),
            as_date(r["dischargedate"]), dt.datetime.now(dt.timezone.utc))


def map_vitalio(r):
    if not nz(r["visitcode"]):
        return None
    return (str(r["auto_number"]), nz(r["visitcode"]), ts_from(r["recorddate"], r["recordtime"]),
            as_num(r["systolic"]), as_num(r["diastolic"]), as_num(r["pulse"]), as_num(r["resp"]),
            as_num(r["tempc"]), as_num(r["spo2"]), dt.datetime.now(dt.timezone.utc))


def map_lab_test(r):
    code = nz(r["item_code"])
    if not code:
        return None
    return (code, nz(r["item_name"]), nz(r["lab_department"]), nz(r["reference_unit"]), nz(r["reference_range"]),
            as_num(r["critical_low"]), as_num(r["critical_high"]), dt.datetime.now(dt.timezone.utc))


def map_result_lab(r):
    if not nz(r["patientcode"]):
        return None
    return (str(r["auto_number"]), nz(r["patientcode"]), nz(r["patientvisitcode"]), nz(r["itemcode"]), nz(r["itemname"]),
            nz(r["resultvalue"]), nz(r["unit"]), nz(r["referencerange"]), nz(r["sampleid"]), nz(r["resultstatus"]),
            ts_from(r["recorddate"], r["recordtime"]), as_ts(r["datetime"]) or ts_from(r["recorddate"], r["recordtime"]),
            dt.datetime.now(dt.timezone.utc))


def map_result_rad(r):
    if not nz(r["patientcode"]):
        return None
    when = ts_from(r["recorddate"], r["recordtime"])
    return (str(r["auto_number"]), nz(r["patientcode"]), nz(r["patientvisitcode"]), nz(r["itemcode"]), nz(r["itemname"]),
            nz(r["templatedata"]), nz(r["viewstatus"]), when, when, dt.datetime.now(dt.timezone.utc))


def map_rx(r):
    if not nz(r["patientcode"]):
        return None
    dosage = " ".join(x for x in (nz(r["dose"]), nz(r["frequency"]), nz(r["instructions"])) if x) or None
    return (str(r["auto_number"]), nz(r["patientcode"]), nz(r["visitcode"]), nz(r["itemcode"]), dosage,
            as_num(r["quantity"]), as_int(r["days"]), ts_from(r["date"], None),
            nz(r["freestatus"]) or nz(r["recordstatus"]), nz(r["locationcode"]), dt.datetime.now(dt.timezone.utc))


def map_bill(source):
    def m(r):
        bill = nz(r["billnumber"])
        if not bill:
            return None
        return (source + ":" + bill, source, bill, nz(r["patientcode"]), ts_from(r["billdate"], None),
                as_num(r["grandtotal"]), nz(r["paymentmode"]), nz(r["locationcode"]), dt.datetime.now(dt.timezone.utc))
    return m


def map_nhif(r):
    if not nz(r["patientcode"]):
        return None
    return (str(r["auto_number"]), nz(r["patientcode"]), nz(r["patientvisitcode"]), ts_from(r["nhifpostingdate"], None),
            as_num(r["nhifclaim"]), nz(r["paymentstatus"]), nz(r["locationcode"]), dt.datetime.now(dt.timezone.utc))


def map_asset(r):
    return (str(r["auto_number"]), nz(r["locationcode"]), nz(r["asset_class"]), nz(r["itemname"]), None,
            nz(r["manufacturername"]), nz(r["model"]), nz(r["serial_number"]), as_date(r["entrydate"]),
            as_num(r["costprice"]), nz(r["itemstatus"]), dt.datetime.now(dt.timezone.utc))


# Each table: the columns to read from MariaDB, the staging target + its key, the row mapper, and a column whose
# value marks a changed row (for --since). Loaded in this order so a later table's patients already have Afya IDs.
JOBS = {
    "patients": {
        "select": """SELECT customercode, customername, customermiddlename, customerlastname, gender, dateofbirth,
                       nationalidnumber, mobilenumber, phonenumber1, emailid1, address1, address2, area, city,
                       maritalstatus, bloodgroup, tpacompany, insuranceplan, insuranceid, registrationdate, dateposted
                     FROM master_customer""",
        "since_col": "dateposted",
        "target": "staging.simbis_master_customer",
        "key": "customercode",
        "columns": ["customercode", "first_name", "middle_name", "last_name", "gender", "dob", "national_id",
                    "phone", "email", "address_line", "town", "marital_status", "blood_group", "payer",
                    "member_no", "registration_date", "updated_at"],
        "map": map_customer,
        "noun": "patients",
    },
    "visits": {
        "select": """SELECT visitcode, patientcode, department, departmentname, consultingdoctorcode,
                       consultationdate, consultationtime, registrationdate, paymentstatus, recordstatus,
                       consultationremarks, referredby, age, gender, locationcode
                     FROM master_visitentry""",
        "since_col": "registrationdate",
        "target": "staging.simbis_master_visitentry",
        "key": "visitcode",
        "columns": ["visitcode", "patientcode", "department", "provider_code", "started_at", "registration_date",
                    "status", "note", "referral_source", "age", "gender", "location_code", "updated_at"],
        "map": map_visit,
        "noun": "visits",
    },
    "facilities": {
        "select": "SELECT locationcode, locationname, operational_beds, status, `timestamp` FROM master_location",
        "since_col": "`timestamp`", "target": "staging.simbis_master_location", "key": "locationcode",
        "columns": ["locationcode", "locationname", "operational_beds", "status", "updated_at"],
        "map": map_location, "noun": "facilities",
    },
    "providers": {
        "select": "SELECT doctorcode, doctorname, specialty, department, locationcode, status, dateposted FROM master_doctor",
        "since_col": "dateposted", "target": "staging.simbis_master_doctor", "key": "doctorcode",
        "columns": ["doctorcode", "doctorname", "specialty", "department", "locationcode", "status", "updated_at"],
        "map": map_doctor, "noun": "providers",
    },
    "payers_insurer": {
        "select": "SELECT insurancecompany AS name, recorddate FROM master_insurancecompany",
        "since_col": "recorddate", "target": "staging.simbis_payer", "key": "payer_key",
        "columns": ["payer_key", "kind", "name", "updated_at"],
        "map": map_payer("insurer"), "noun": "insurers",
    },
    "payers_tpa": {
        "select": "SELECT tpacompany AS name, recorddate FROM master_tpacompany",
        "since_col": "recorddate", "target": "staging.simbis_payer", "key": "payer_key",
        "columns": ["payer_key", "kind", "name", "updated_at"],
        "map": map_payer("tpa"), "noun": "TPAs",
    },
    "products_service": {
        "select": "SELECT itemcode, itemname, categoryname, NULL AS unit, rateperunit, updatetime FROM master_services",
        "since_col": "updatetime", "target": "staging.simbis_product", "key": "product_key",
        "columns": ["product_key", "product_type", "itemcode", "itemname", "category", "unit", "list_price",
                    "generic_name", "manufacturer", "formula", "updated_at"],
        "map": map_product("service"), "noun": "services",
    },
    "products_drug": {
        "select": """SELECT itemcode, itemname, categoryname, unitname_abbreviation AS unit, rateperunit,
                       genericname, manufacturername, formula, updatetime FROM master_medicine""",
        "since_col": "updatetime", "target": "staging.simbis_product", "key": "product_key",
        "columns": ["product_key", "product_type", "itemcode", "itemname", "category", "unit", "list_price",
                    "generic_name", "manufacturer", "formula", "updated_at"],
        "map": map_product("drug"), "noun": "drugs",
    },
    "products_item": {
        "select": "SELECT itemcode, itemname, categoryname, unitname_abbreviation AS unit, rateperunit, updatetime FROM master_item",
        "since_col": "updatetime", "target": "staging.simbis_product", "key": "product_key",
        "columns": ["product_key", "product_type", "itemcode", "itemname", "category", "unit", "list_price",
                    "generic_name", "manufacturer", "formula", "updated_at"],
        "map": map_product("item"), "noun": "items",
    },
    "ip_admissions": {
        "select": """SELECT visitcode, patientcode, department, consultingdoctorcode, consultationdate, consultationtime,
                       registrationdate, visittype, recordstatus, admissionnotes, locationcode FROM master_ipvisitentry""",
        "since_col": "registrationdate", "target": "staging.simbis_master_ipvisitentry", "key": "visitcode",
        "columns": ["visitcode", "patientcode", "department", "provider_code", "admitted_at", "registration_date",
                    "admission_type", "status", "note", "location_code", "updated_at"],
        "map": map_ipvisit, "noun": "inpatient visits"},
    "discharge_summaries": {
        "select": """SELECT patientvisitcode, wardnumber, bednumber, admissiondate, dischargedate, history_finding,
                       rx_medication, returndate, updatetime FROM dischargesummary""",
        "since_col": "updatetime", "target": "staging.simbis_dischargesummary", "key": "patientvisitcode",
        "columns": ["patientvisitcode", "ward", "bed", "admission_date", "discharge_date", "summary", "advice",
                    "author_code", "follow_up_date", "disposition", "updated_at"],
        "map": map_discharge, "noun": "discharge summaries"},
    "op_diagnoses": {
        "select": """SELECT auto_number, patientvisitcode, primaryicdcode, secicdcode, consultationdate, consultationtime
                     FROM consultation_icd""",
        "since_col": "consultationdate", "target": "staging.simbis_consultation_icd", "key": "dx_key",
        "columns": ["dx_key", "patientvisitcode", "primary_icd", "secondary_icd", "recorded_at", "updated_at"],
        "map": map_consult_icd, "noun": "OP diagnoses"},
    "ip_diagnoses": {
        "select": "SELECT auto_number, patientvisitcode, primaryicdcode, secicdcode, dischargedate FROM discharge_icd",
        "since_col": "dischargedate", "target": "staging.simbis_discharge_icd", "key": "dx_key",
        "columns": ["dx_key", "patientvisitcode", "primary_icd", "secondary_icd", "recorded_at", "updated_at"],
        "map": map_discharge_icd, "noun": "IP diagnoses"},
    "vitals": {
        "select": "SELECT auto_number, visitcode, recorddate, recordtime, systolic, diastolic, pulse, resp, tempc, spo2 FROM ip_vitalio",
        "since_col": "recorddate", "target": "staging.simbis_ip_vitalio", "key": "vital_key",
        "columns": ["vital_key", "visitcode", "observed_at", "systolic", "diastolic", "pulse", "resp", "tempc", "spo2", "updated_at"],
        "map": map_vitalio, "noun": "vitals"},
    "lab_tests": {
        "select": "SELECT item_code, item_name, lab_department, reference_unit, reference_range, critical_low, critical_high FROM lab_tests",
        "since_col": None, "target": "staging.simbis_lab_tests", "key": "item_code",
        "columns": ["item_code", "item_name", "lab_department", "reference_unit", "reference_range", "critical_low", "critical_high", "updated_at"],
        "map": map_lab_test, "noun": "lab tests"},
    "lab_results": {
        "select": """SELECT auto_number, patientcode, patientvisitcode, itemcode, itemname, resultvalue, unit,
                       referencerange, sampleid, resultstatus, recorddate, recordtime, `datetime` FROM resultentry_lab""",
        "since_col": "recorddate", "target": "staging.simbis_resultentry_lab", "key": "row_key",
        "columns": ["row_key", "patientcode", "patientvisitcode", "itemcode", "itemname", "resultvalue", "unit",
                    "referencerange", "sampleid", "resultstatus", "ordered_at", "resulted_at", "updated_at"],
        "map": map_result_lab, "noun": "lab results"},
    "radiology": {
        "select": """SELECT auto_number, patientcode, patientvisitcode, itemcode, itemname, templatedata, viewstatus,
                       recorddate, recordtime FROM resultentry_radiology""",
        "since_col": "recorddate", "target": "staging.simbis_resultentry_radiology", "key": "row_key",
        "columns": ["row_key", "patientcode", "patientvisitcode", "itemcode", "itemname", "report_text", "status",
                    "ordered_at", "issued_at", "updated_at"],
        "map": map_result_rad, "noun": "radiology reports"},
    "prescriptions": {
        "select": """SELECT auto_number, patientcode, visitcode, itemcode, dose, frequency, instructions, quantity,
                       days, `date`, freestatus, recordstatus, locationcode FROM ipmedicine_prescription""",
        "since_col": "`date`", "target": "staging.simbis_ipmedicine_prescription", "key": "rx_key",
        "columns": ["rx_key", "patientcode", "visitcode", "itemcode", "dosage_text", "quantity", "duration_days",
                    "prescribed_at", "status", "location_code", "updated_at"],
        "map": map_rx, "noun": "prescriptions"},
    "bills_lab": {
        "select": "SELECT billnumber, patientcode, billdate, grandtotal, paymentmode, locationcode FROM billing_lab",
        "since_col": "billdate", "target": "staging.simbis_bill", "key": "bill_key",
        "columns": ["bill_key", "source", "billnumber", "patientcode", "billdate", "grandtotal", "payment_mode", "location_code", "updated_at"],
        "map": map_bill("lab"), "noun": "lab bills"},
    "bills_radiology": {
        "select": "SELECT billnumber, patientcode, billdate, grandtotal, paymentmode, locationcode FROM billing_radiology",
        "since_col": "billdate", "target": "staging.simbis_bill", "key": "bill_key",
        "columns": ["bill_key", "source", "billnumber", "patientcode", "billdate", "grandtotal", "payment_mode", "location_code", "updated_at"],
        "map": map_bill("radiology"), "noun": "radiology bills"},
    "bills_pharmacy": {
        "select": "SELECT billnumber, patientcode, billdate, grandtotal, paymentmode, locationcode FROM billing_pharmacy",
        "since_col": "billdate", "target": "staging.simbis_bill", "key": "bill_key",
        "columns": ["bill_key", "source", "billnumber", "patientcode", "billdate", "grandtotal", "payment_mode", "location_code", "updated_at"],
        "map": map_bill("pharmacy"), "noun": "pharmacy bills"},
    "claims_nhif": {
        "select": "SELECT auto_number, patientcode, patientvisitcode, nhifpostingdate, nhifclaim, paymentstatus, locationcode FROM ip_nhifprocessing",
        "since_col": "nhifpostingdate", "target": "staging.simbis_ip_nhifprocessing", "key": "claim_key",
        "columns": ["claim_key", "patientcode", "patientvisitcode", "submitted_at", "nhif_claim", "status", "location_code", "updated_at"],
        "map": map_nhif, "noun": "NHIF claims"},
    "assets": {
        "select": """SELECT auto_number, locationcode, asset_class, itemname, manufacturername, model, serial_number,
                       entrydate, costprice, itemstatus FROM assets_register""",
        "since_col": "entrydate", "target": "staging.simbis_assets_register", "key": "asset_key",
        "columns": ["asset_key", "facility_location", "asset_class", "name", "device_type", "manufacturer", "model",
                    "serial_number", "acquired_on", "purchase_cost", "status", "updated_at"],
        "map": map_asset, "noun": "assets"},
}


def run_job(job, my, pg, since):
    cols = job["columns"]
    upsert = (f"INSERT INTO {job['target']} ({', '.join(cols)}) VALUES ({', '.join(['%s'] * len(cols))}) "
              f"ON CONFLICT ({job['key']}) DO UPDATE SET "
              f"{', '.join(f'{c} = EXCLUDED.{c}' for c in cols if c != job['key'])}, landed_at = now()")
    use_since = bool(since and job.get("since_col"))
    query = job["select"] + (f" WHERE {job['since_col']} >= %s" if use_since else "")
    read = written = skipped = 0
    with my.cursor() as mc, pg.cursor() as pc:
        mc.execute(query, (since,) if use_since else ())
        batch = []
        for row in mc:
            read += 1
            mapped = job["map"](row)
            if mapped is None:
                skipped += 1
                continue
            batch.append(mapped)
            if len(batch) >= BATCH:
                pc.executemany(upsert, batch)
                pg.commit()
                written += len(batch)
                batch.clear()
        if batch:
            pc.executemany(upsert, batch)
            pg.commit()
            written += len(batch)
    print(f"simbis-loader: {job['noun']}: read {read}, landed {written}, skipped {skipped}", flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--table", choices=[*JOBS, "all"], default="all", help="which table(s) to load")
    ap.add_argument("--check", action="store_true",
                    help="dry-run every job's SELECT (no rows read, nothing written) and list the ones that fail")
    ap.add_argument("--since", help="only rows changed on/after this date (YYYY-MM-DD)")
    args = ap.parse_args()
    jobs = JOBS.values() if args.table == "all" else [JOBS[args.table]]

    my = pymysql.connect(
        host=os.environ["SIMBIS_MYSQL_HOST"], port=int(os.environ.get("SIMBIS_MYSQL_PORT", "3306")),
        user=os.environ["SIMBIS_MYSQL_USER"], password=os.environ.get("SIMBIS_MYSQL_PASSWORD", ""),
        database=os.environ["SIMBIS_MYSQL_DB"], charset=os.environ.get("SIMBIS_MYSQL_CHARSET", "latin1"),
        cursorclass=pymysql.cursors.SSDictCursor, init_command="SET sql_mode=''", read_timeout=600,
    )
    if args.check:
        bad = 0
        for name, job in ((n, j) for n, j in JOBS.items() if j in list(jobs)):
            try:
                with my.cursor() as mc:
                    mc.execute(f"SELECT * FROM ({job['select']}) AS q LIMIT 0")
                print(f"simbis-loader: check {name}: ok", flush=True)
            except pymysql.err.Error as e:
                bad += 1
                print(f"simbis-loader: check {name}: FAIL {e}", flush=True)
        my.close()
        return 1 if bad else 0
    try:
        with psycopg.connect(os.environ["STAGING_DSN"], application_name="hdw-simbis-loader") as pg:
            for job in jobs:
                run_job(job, my, pg, args.since)
    finally:
        my.close()
    print("simbis-loader: done", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
