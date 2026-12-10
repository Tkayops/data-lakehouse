"""Creates the Superset dashboards from the de-identified mart views. Idempotent; runs after bootstrap.py.

Five dashboards: Health Overview (the original six views) and one per area of the planning whiteboard:
Costs and Insurance, Clinical Services, Pharmacy, and Operations.

Dataset access per Superset role mirrors the policy layer's aggregate rules (policy/hdw/data.json):
a role sees a mart view only if its Keycloak role has some access to every domain the view is built from.
A dashboard is listed for the roles that can read all of its views.
"""
from __future__ import annotations

import json

from superset.app import create_app

app = create_app()

# Each mart view, the column that holds its date (None when it has none) and the domains it is built from.
VIEWS = {
    "inpatient_monthly": ("month", ["clinical_inpatient"]),
    "outpatient_monthly": ("month", ["clinical_outpatient"]),
    "claims_monthly": ("month", ["claims"]),
    "finance_monthly": ("month", ["finance"]),
    "sales_monthly": ("month", ["sales"]),
    "procurement_monthly": ("month", ["procurement"]),
    "cost_by_category_monthly": ("month", ["finance"]),
    "insurance_benefits_yearly": (None, ["claims"]),
    "preauthorization_quarterly": ("quarter", ["claims"]),
    "investigations_monthly": ("month", ["diagnostics"]),
    "theatre_monthly": ("month", ["clinical_inpatient"]),
    "inpatient_bed_occupancy_monthly": ("month", ["clinical_inpatient", "operations"]),
    "pharmacy_dispensing_monthly": ("month", ["pharmacy"]),
    "pharmacy_availability_monthly": ("month", ["pharmacy"]),
    "operations_assets": (None, ["operations"]),
    "operations_staffing_monthly": ("month", ["operations"]),
    "operations_utilities_monthly": ("month", ["operations"]),
    # Pipeline monitoring (migration 046): counts and rule names only. No role domain lists "pipeline", so only Admin sees it.
    "pipeline_validation_latest": ("run_at", ["pipeline"]),
    "pipeline_validation_history": ("run_at", ["pipeline"]),
    "pipeline_ingest": ("run_at", ["pipeline"]),
    "pipeline_held_back": ("run_at", ["pipeline"]),
    "pipeline_qa_audit": ("run_at", ["pipeline"]),
    # Held-back data (migration 049): values and patterns, no patient codes; rare values bucketed. Admin only.
    "held_back_summary": (None, ["pipeline"]),
    "held_back_lab_value": (None, ["pipeline"]),
    "held_back_lab_test": (None, ["pipeline"]),
    "held_back_lab_month": ("month", ["pipeline"]),
    "held_back_other": (None, ["pipeline"]),
    # Rejected rows (migration 052): row level but pseudonymised (no patient or visit codes). Admin only.
    "rejected_rows": ("month", ["pipeline"]),
    # Lineage (migration 051): table, row and column names and counts only. Admin only.
    "lineage_tables": ("run_at", ["pipeline"]),
    "lineage_tables_by_output": (None, ["pipeline"]),
    "lineage_columns": (None, ["pipeline"]),
    "lineage_column_summary": (None, ["pipeline"]),
    "lineage_changes": (None, ["pipeline"]),
    "lineage_history": ("run_at", ["pipeline"]),
}
# Domains each Superset role's Keycloak role can read at some level (policy/hdw/data.json).
ROLE_DOMAINS = {
    "hdw_executive": {"core", "clinical_inpatient", "clinical_outpatient", "claims", "finance", "sales", "procurement",
                      "diagnostics", "pharmacy", "operations"},
    "hdw_finance": {"core", "clinical_inpatient", "clinical_outpatient", "claims", "finance", "sales", "procurement",
                    "diagnostics", "pharmacy", "operations"},
    "hdw_sales": {"clinical_outpatient", "finance", "sales"},
    "hdw_procurement": {"clinical_inpatient", "clinical_outpatient", "finance", "procurement", "diagnostics", "pharmacy",
                        "operations"},
}


def readable(role: str) -> set[str]:
    return {v for v, (_, domains) in VIEWS.items() if set(domains) <= ROLE_DOMAINS[role]}


def since(col: str, months: int) -> dict:
    return {"expressionType": "SQL", "clause": "WHERE",
            "sqlExpression": f"{col} >= date_trunc('month', now()) - interval '{months} months'"}


def where(sql: str) -> dict:
    return {"expressionType": "SQL", "clause": "WHERE", "sqlExpression": sql}


LAST_12 = since("month", 12)
LAST_24 = since("month", 24)
LATEST_YEAR = where("benefit_year = EXTRACT(YEAR FROM now())")  # Superset refuses sub-queries in custom SQL


def metric(sql: str, label: str) -> dict:
    return {"expressionType": "SQL", "sqlExpression": sql, "label": label, "optionName": "m_" + label.lower().replace(" ", "_")}


def rate(part: str, whole: str) -> str:
    return f"ROUND(100.0 * SUM({part}) / NULLIF(SUM({whole}), 0), 1)"


def big_number(label, sql, sub, fmt="SMART_NUMBER", filters=(LAST_12,)):
    return {"viz_type": "big_number_total", "metric": metric(sql, label), "subheader": sub, "y_axis_format": fmt,
            "adhoc_filters": list(filters), "time_range": "No filter"}


def series(viz, metrics, groupby=None, fmt="SMART_NUMBER", x="month", stack=False, filters=None, grain="P1M"):
    p = {"viz_type": viz, "x_axis": x, "metrics": metrics, "groupby": groupby or [],
         "adhoc_filters": list(filters if filters is not None else [LAST_24]),
         "time_range": "No filter", "row_limit": 10000, "show_legend": True, "rich_tooltip": True, "y_axis_format": fmt,
         "truncate_metric": True}
    if x in ("month", "quarter"):
        p["time_grain_sqla"] = grain
    if stack:
        p["stack"] = "Stack"
    return p


def table(groupby, metrics, order, filters=(LAST_12,), limit=10):
    return {"viz_type": "table", "query_mode": "aggregate", "groupby": groupby, "metrics": metrics,
            "timeseries_limit_metric": order, "order_desc": True, "row_limit": limit,
            "adhoc_filters": list(filters), "time_range": "No filter"}


DENIAL = "ROUND(SUM(denial_rate_pct * claims) / NULLIF(SUM(CASE WHEN denial_rate_pct IS NOT NULL THEN claims END), 0), 1)"
# Weighted from the view's own rate: small decision counts are suppressed, so adding them up would blank the total.
APPROVAL = "ROUND(SUM(approval_rate_pct * requests) / NULLIF(SUM(CASE WHEN approval_rate_pct IS NOT NULL THEN requests END), 0), 1)"

OVERVIEW = [  # (key, view, title, params, width)
    ("adm", "inpatient_monthly", "Admissions", big_number("Admissions", "SUM(admissions)", "last 12 months"), 3),
    ("deny", "claims_monthly", "Claim denial rate", big_number("Denial rate", "SUM(denial_rate_pct * claims) / NULLIF(SUM(CASE WHEN denial_rate_pct IS NOT NULL THEN claims END), 0)", "% of claims, last 12 months", ",.1f"), 3),
    ("net", "finance_monthly", "Net income", big_number("Net income", "SUM(net)", "revenue minus expenses, last 12 months"), 3),
    ("sales", "sales_monthly", "Sales revenue", big_number("Sales revenue", "SUM(revenue)", "fulfilled orders, last 12 months"), 3),
    ("adm_line", "inpatient_monthly", "Admissions by facility", series("echarts_timeseries_line", [metric("SUM(admissions)", "Admissions")], ["facility_id"]), 6),
    ("los", "inpatient_monthly", "Length of stay and 30-day readmissions",
     series("echarts_timeseries_line", [metric("ROUND(AVG(avg_length_of_stay_days), 2)", "Avg length of stay (days)"),
                                        metric("ROUND(SUM(readmission_rate_pct * admissions) / NULLIF(SUM(CASE WHEN readmission_rate_pct IS NOT NULL THEN admissions END), 0), 1)", "Readmission rate %")]), 6),
    ("noshow", "outpatient_monthly", "Outpatient no-show rate",
     series("echarts_timeseries_line", [metric("ROUND(SUM(no_show_rate_pct * visits_due) / NULLIF(SUM(CASE WHEN no_show_rate_pct IS NOT NULL THEN visits_due END), 0), 1)", "No-show rate %")], fmt=",.1f"), 6),
    ("payer", "claims_monthly", "Denial rate by payer",
     series("echarts_timeseries_bar", [metric(DENIAL, "Denial rate %")], x="payer_name", fmt=",.1f"), 6),
    ("pnl", "finance_monthly", "Revenue, expenses and collections",
     series("echarts_timeseries_line", [metric("SUM(revenue)", "Revenue"), metric("SUM(expenses)", "Expenses"), metric("SUM(collections)", "Cash collected")]), 6),
    ("cat", "sales_monthly", "Sales revenue by product category",
     series("echarts_timeseries_bar", [metric("SUM(revenue)", "Revenue")], ["product_category"], stack=True), 6),
    ("spend", "procurement_monthly", "Procurement spend by facility",
     series("echarts_timeseries_bar", [metric("SUM(spend)", "Spend")], ["facility_id"], stack=True), 6),
    ("vendors", "procurement_monthly", "Top vendors by spend",
     table(["vendor_name"], [metric("SUM(spend)", "Spend"), metric("ROUND(AVG(avg_lead_time_days), 1)", "Avg lead time (days)")],
           metric("SUM(spend)", "Spend")), 6),
]

LAST_4Q = since("quarter", 12)
COSTS = [
    ("charges", "cost_by_category_monthly", "Patient charges", big_number("Charges", "SUM(total_amount)", "all care settings, last 12 months"), 4),
    ("preauth_rate", "preauthorization_quarterly", "Pre-authorisations approved",
     big_number("Approved", APPROVAL, "% approved in full or in part, last 4 quarters", ",.1f", [LAST_4Q]), 4),
    ("limit_used", "insurance_benefits_yearly", "Benefit limits used",
     big_number("Limit used", rate("benefits_used", "benefits_used + benefits_remaining"), "% of annual limits used, this year", ",.1f", [LATEST_YEAR]), 4),
    ("by_cat", "cost_by_category_monthly", "Charges per month by cost category",
     series("echarts_timeseries_bar", [metric("SUM(total_amount)", "Charges")], ["category"], stack=True), 6),
    ("per_stay", "cost_by_category_monthly", "Average inpatient charge per stay, by category",
     series("echarts_timeseries_bar", [metric("ROUND(SUM(total_amount) / NULLIF(SUM(encounters), 0), 2)", "Average per stay")],
            x="category", filters=[LAST_12, where("care_setting = 'inpatient'")]), 6),
    ("decisions", "preauthorization_quarterly", "Pre-authorisation decisions per quarter",
     series("echarts_timeseries_bar", [metric("SUM(approved)", "Approved"), metric("SUM(partially_approved)", "Partly approved"),
                                       metric("SUM(denied)", "Denied"), metric("SUM(pending)", "Pending")],
            x="quarter", stack=True, filters=[since("quarter", 24)], grain="P3M"), 6),
    ("insurer_rate", "preauthorization_quarterly", "Pre-authorisation approval rate by insurer",
     series("echarts_timeseries_bar", [metric(APPROVAL, "Approved %")],
            x="payer_name", fmt=",.1f", filters=[LAST_4Q]), 6),
    ("benefits", "insurance_benefits_yearly", "Premiums and benefits by insurer and cover, this year",
     table(["payer_name", "coverage_type"],
           [metric("SUM(members)", "Members"), metric("SUM(premiums_due)", "Premiums due"), metric("SUM(premiums_paid)", "Premiums paid"),
            metric("SUM(benefits_used)", "Benefits used"), metric(rate("benefits_used", "benefits_used + benefits_remaining"), "Limit used %")],
           metric("SUM(benefits_used)", "Benefits used"), [LATEST_YEAR], 20), 12),
]

CLINICAL = [
    ("tests", "investigations_monthly", "Tests and scans ordered", big_number("Orders", "SUM(orders)", "last 12 months"), 4),
    ("theatre_cancel", "theatre_monthly", "Theatre cancellations",
     big_number("Cancelled", "SUM(cancellation_rate_pct * bookings) / NULLIF(SUM(CASE WHEN cancellation_rate_pct IS NOT NULL THEN bookings END), 0)", "% of bookings cancelled or postponed, last 12 months", ",.1f"), 4),
    ("occupancy", "inpatient_bed_occupancy_monthly", "Bed occupancy",
     big_number("Occupancy", "SUM(occupancy_pct * beds) / NULLIF(SUM(beds), 0)", "% of beds, average over the last 12 months", ",.1f"), 4),
    ("orders", "investigations_monthly", "Orders per month: lab and imaging",
     series("echarts_timeseries_bar", [metric("SUM(orders)", "Orders")], ["category"], stack=True), 6),
    ("turnaround", "investigations_monthly", "Turnaround time (order-weighted median hours)",
     series("echarts_timeseries_line", [metric("ROUND(SUM(median_turnaround_hours * orders) / NULLIF(SUM(CASE WHEN median_turnaround_hours IS NOT NULL THEN orders END), 0), 1)", "Hours")],
            ["category"], fmt=",.1f"), 6),
    ("bookings", "theatre_monthly", "Theatre bookings: completed and cancelled",
     series("echarts_timeseries_bar", [metric("SUM(completed)", "Completed"), metric("SUM(cancelled_or_postponed)", "Cancelled or postponed")], stack=True), 6),
    ("beds", "inpatient_bed_occupancy_monthly", "Bed occupancy by facility",
     series("echarts_timeseries_line", [metric("ROUND(SUM(occupancy_pct * beds) / NULLIF(SUM(beds), 0), 1)", "Occupancy %")], ["facility_id"], fmt=",.1f"), 6),
    ("top_tests", "investigations_monthly", "Most-ordered tests, last 12 months",
     table(["test_name", "category"], [metric("SUM(orders)", "Orders"), metric("SUM(cancelled)", "Cancelled"),
                                       metric("ROUND(SUM(abnormal_pct * orders) / NULLIF(SUM(CASE WHEN abnormal_pct IS NOT NULL THEN orders END), 0), 1)", "Abnormal %")],
           metric("SUM(orders)", "Orders"), limit=15), 12),
]

PHARMACY = [
    ("fill", "pharmacy_dispensing_monthly", "Prescriptions dispensed in full",
     big_number("Filled", rate("dispensed", "prescriptions"), "% of prescriptions, last 12 months", ",.1f"), 4),
    ("value", "pharmacy_dispensing_monthly", "Value dispensed", big_number("Value", "SUM(dispensed_value)", "last 12 months"), 4),
    ("stockouts", "pharmacy_availability_monthly", "Stock-outs",
     big_number("Stock-outs", "SUM(CASE WHEN out_of_stock THEN 1 ELSE 0 END)", "medicine-months out of stock, last 12 months"), 4),
    ("fill_line", "pharmacy_dispensing_monthly", "Fill rate per month",
     series("echarts_timeseries_line", [metric(rate("dispensed", "prescriptions"), "Dispensed in full %")], fmt=",.1f"), 6),
    ("outcome", "pharmacy_dispensing_monthly", "Prescriptions per month by outcome",
     series("echarts_timeseries_bar", [metric("SUM(dispensed)", "Dispensed in full"), metric("SUM(part_dispensed)", "Part-filled"),
                                       metric("SUM(not_dispensed)", "Not filled")], stack=True), 6),
    ("short", "pharmacy_availability_monthly", "Medicines most often out of stock, last 12 months",
     table(["medicine", "atc_code"], [metric("SUM(CASE WHEN out_of_stock THEN 1 ELSE 0 END)", "Months out of stock"),
                                      metric("SUM(CASE WHEN at_or_below_reorder_point THEN 1 ELSE 0 END)", "Months at or below reorder point")],
           metric("SUM(CASE WHEN out_of_stock THEN 1 ELSE 0 END)", "Months out of stock"), limit=15), 6),
    ("top_value", "pharmacy_dispensing_monthly", "Medicines by value dispensed, last 12 months",
     table(["medicine"], [metric("SUM(dispensed_value)", "Value"), metric("SUM(prescriptions)", "Prescriptions"),
                          metric(rate("dispensed", "prescriptions"), "Filled %")],
           metric("SUM(dispensed_value)", "Value"), limit=15), 6),
]

OPERATIONS = [
    ("util_cost", "operations_utilities_monthly", "Utility costs", big_number("Utilities", "SUM(cost)", "all facilities, last 12 months"), 4),
    ("shift_fill", "operations_staffing_monthly", "Shifts worked as planned",
     big_number("Shifts filled", rate("worked_shifts", "planned_shifts"), "% of planned shifts worked, last 12 months", ",.1f"), 4),
    ("overdue", "operations_assets", "Assets overdue for servicing", big_number("Overdue", "SUM(overdue_for_service)", "now, all facilities", filters=()), 4),
    ("util_line", "operations_utilities_monthly", "Utility cost per month",
     series("echarts_timeseries_bar", [metric("SUM(cost)", "Cost")], ["utility"], stack=True), 6),
    ("staff_line", "operations_staffing_monthly", "Shift fill rate by staff role",
     series("echarts_timeseries_line", [metric(rate("worked_shifts", "planned_shifts"), "Filled %")], ["staff_role"], fmt=",.1f"), 6),
    ("assets", "operations_assets", "Assets and maintenance, last 12 months",
     table(["asset_class", "device_type"],
           [metric("SUM(assets)", "Assets"), metric("SUM(in_service)", "In service"), metric("SUM(under_repair)", "Under repair"),
            metric("SUM(overdue_for_service)", "Overdue for service"), metric("SUM(downtime_hours_last_12_months)", "Downtime hours"),
            metric("SUM(maintenance_cost_last_12_months)", "Maintenance cost")],
           metric("SUM(maintenance_cost_last_12_months)", "Maintenance cost"), (), 20), 12),
]


RULES_ONLY = where("kind = 'rule'")


def count_rule(label, status, sub):
    return big_number(label, f"SUM(CASE WHEN status = '{status}' THEN 1 ELSE 0 END)", sub, filters=(RULES_ONLY,))


def raw_table(columns, order_by, filters=(), limit=50):
    return {"viz_type": "table", "query_mode": "raw", "all_columns": columns, "order_by_cols": [json.dumps([order_by, False])],
            "row_limit": limit, "adhoc_filters": list(filters), "time_range": "No filter"}


PIPELINE = [
    ("p_pass", "pipeline_validation_latest", "Rules passed", count_rule("Passed", "pass", "latest run"), 3),
    ("p_fail", "pipeline_validation_latest", "Rules failed", count_rule("Failed", "fail", "latest run"), 3),
    ("p_warn", "pipeline_validation_latest", "Rules with warnings", count_rule("Warnings", "warn", "latest run"), 3),
    ("p_rows", "pipeline_ingest", "Rows built into the warehouse", big_number("Rows", "SUM(build_rows)", "all tables, latest run", filters=()), 3),
    ("p_status", "pipeline_validation_latest", "Rule results by type",
     series("echarts_timeseries_bar", [metric("COUNT(*)", "Rules")], ["status"], x="rule_type", stack=True, filters=[RULES_ONLY]), 6),
    ("p_hist", "pipeline_validation_history", "Passed, failed and warned per run",
     raw_table(["run_at", "rules", "passed", "failed", "warned", "errored", "tables_built"], "run_at", limit=15), 6),
    ("p_failing", "pipeline_validation_latest", "Rules that failed or warned (latest run)",
     raw_table(["rule", "target", "rule_type", "status", "failing_rows", "message"], "failing_rows",
               [where("kind = 'rule' AND status <> 'pass'")], 50), 12),
    ("p_ingest", "pipeline_ingest", "Rows that came in, per table",
     raw_table(["table_name", "build_rows", "live_rows", "published", "run_at"], "build_rows", limit=60), 6),
    ("p_held", "pipeline_held_back", "Source rows held back or placed on a placeholder",
     raw_table(["reason", "source_rows"], "source_rows", limit=20), 6),
    ("p_outcome", "pipeline_qa_audit", "QA audit: rules by outcome",
     series("echarts_timeseries_bar", [metric("COUNT(*)", "Rules")], x="outcome", filters=[]), 6),
    ("p_warnonly", "pipeline_qa_audit", "Failing rules that are warnings only (did not block publish)",
     raw_table(["table_name", "column_name", "rule_type", "failing_rows", "message"], "failing_rows",
               [where("outcome LIKE 'FAILED, WARNING%'")], 50), 6),
    ("p_rules", "pipeline_qa_audit", "QA audit: every rule, its severity and outcome (latest run)",
     raw_table(["table_name", "column_name", "rule_type", "severity", "outcome", "failing_rows"], "table_name", (), 500), 12),
]

def agg_table(groupby, metrics, order, filters=(), limit=50):
    return {"viz_type": "table", "query_mode": "aggregate", "groupby": groupby, "metrics": metrics,
            "timeseries_limit_metric": order, "order_desc": True, "row_limit": limit,
            "adhoc_filters": list(filters), "time_range": "No filter"}


HELD = [
    ("h_total", "held_back_summary", "Rows held back",
     big_number("Held back", "SUM(source_rows)", "all reasons, latest run", filters=(where("what <> 'visit (kept)'"),)), 4),
    ("h_lab", "held_back_summary", "Lab results held back",
     big_number("Lab results", "SUM(source_rows)", "no interpretation", filters=(where("what = 'lab result'"),)), 4),
    ("h_kept", "held_back_summary", "Visits kept with a gap",
     big_number("Kept", "SUM(source_rows)", "doctor blank or location placeholder", filters=(where("what = 'visit (kept)'"),)), 4),
    ("h_reason", "held_back_summary", "Rows held back, by reason",
     series("echarts_timeseries_bar", [metric("SUM(source_rows)", "Rows")], x="reason", filters=[]), 12),
    ("h_values", "held_back_lab_value", "Held-back lab results: each unique value and how many",
     agg_table(["reason", "value_text"], [metric("SUM(results)", "Results"), metric("COUNT(DISTINCT test_code)", "Tests")],
               metric("SUM(results)", "Results"), limit=200), 12),
    ("h_value_test", "held_back_lab_value", "Value by test: which test produces which values",
     agg_table(["test_name", "value_text", "unit"], [metric("SUM(results)", "Results")], metric("SUM(results)", "Results"), limit=300), 12),
    ("h_tests", "held_back_lab_test", "Held-back lab results by test",
     agg_table(["test_name", "reason", "unit"],
               [metric("SUM(results)", "Results"), metric("MAX(distinct_values)", "Distinct values"), metric("SUM(with_range)", "With a range"),
                metric("MIN(min_number)", "Lowest number"), metric("MAX(max_number)", "Highest number"),
                metric("MIN(first_seen)", "First seen"), metric("MAX(last_seen)", "Last seen")],
               metric("SUM(results)", "Results"), limit=100), 12),
    ("h_month", "held_back_lab_month", "Held-back lab results per month, by reason",
     series("echarts_timeseries_bar", [metric("SUM(results)", "Results")], ["reason"], stack=True, filters=[]), 12),
    ("h_other", "held_back_other", "Bills, orders, diagnoses and visits: what is affected",
     agg_table(["what", "reason", "dim", "label"], [metric("SUM(source_rows)", "Rows"), metric("SUM(amount)", "Amount")],
               metric("SUM(source_rows)", "Rows"), limit=300), 12),
]

LINEAGE = [
    ("l_out", "lineage_tables_by_output", "Output tables tracked", big_number("Tables", "COUNT(*)", "tables the pipeline builds, latest run", filters=()), 4),
    ("l_in", "lineage_tables", "Source tables read", big_number("Sources", "COUNT(DISTINCT table_in)", "tables read, latest run", filters=()), 4),
    ("l_chg", "lineage_changes", "Changes since the previous run", big_number("Changes", "COUNT(*)", "links, row counts and columns", filters=()), 4),
    ("l_tables", "lineage_tables_by_output", "Tables in vs tables out: rows in, rows out and the difference, per output table",
     agg_table(["table_out", "live_table"], [metric("MAX(inputs)", "Inputs"), metric("SUM(rows_in_total)", "Rows in"), metric("MAX(rows_out)", "Rows out"),
                                              metric("SUM(difference)", "Difference"), metric("MAX(difference_pct)", "Difference %")],
               metric("SUM(difference)", "Difference"), limit=100), 12),
    ("l_edges", "lineage_tables", "Each source and the table it feeds: rows in vs rows out",
     raw_table(["table_in", "table_out", "source_kind", "rows_in", "rows_out", "rows_live", "difference", "difference_pct"], "difference", limit=300), 12),
    ("l_colsum", "lineage_column_summary", "Columns in vs columns out, per output table",
     agg_table(["table_out"], [metric("SUM(columns_out)", "Columns out"), metric("SUM(carried)", "Carried (same name)"),
                               metric("SUM(output_only)", "New / derived / renamed"), metric("SUM(source_only)", "In source only")],
               metric("SUM(source_only)", "In source only"), limit=100), 12),
    ("l_cols", "lineage_columns", "Column detail: which columns are carried, new or left behind",
     raw_table(["table_out", "column_name", "data_type", "status", "table_in"], "table_out", limit=1000), 12),
    ("l_changes", "lineage_changes", "What changed since the previous run",
     raw_table(["change_type", "item", "before", "after", "delta"], "change_type", limit=300), 12),
    ("l_hist", "lineage_history", "Pipeline shape per run", raw_table(["run_at", "links", "output_tables", "input_tables", "columns_recorded"], "run_at", limit=30), 12),
]

NOTE = ("**De-identified aggregates.** Figures come from the `mart` views; counts under 5 are hidden. "
        "Row-level detail is available only through the Data API, subject to policy and audit.")

REJECTED_NOTE = ("**Rejected data, Admin only.** Every value the pipeline refused, blanked or warned about: the table, the column, the value, and the rule it broke. "
                 "Patient and visit codes are replaced by one-way pseudonyms (the same patient shows as the same token) and dates are cut to the month. "
                 "Sensitive or confidential records are counted but not listed. Rule locations name the dbt file to change.")

REJECTED_COLS = ["source_table", "source_column", "rejected_value", "rule_broken", "outcome", "item", "facility", "month",
                 "context", "patient_key", "visit_key", "rule_location"]
REJECTED = [
    ("r_total", "rejected_rows", "Rejected or warned values", big_number("Rows", "SUM(row_count)", "all tables, as of the latest run", filters=()), 4),
    ("r_out", "rejected_rows", "Rows left out of the warehouse",
     big_number("Left out", "SUM(row_count)", "refused by a rule", filters=(where("outcome = 'Row left out of the warehouse'"),)), 4),
    ("r_kept", "rejected_rows", "Kept but blanked, placeholder or warned",
     big_number("Kept", "SUM(row_count)", "published with a gap or a warning", filters=(where("outcome <> 'Row left out of the warehouse' AND outcome NOT LIKE 'Counted%'"),)), 4),
    ("r_by_rule", "rejected_rows", "Rows by rule broken",
     agg_table(["source_table", "source_column", "rule_broken", "outcome"], [metric("SUM(row_count)", "Rows")], metric("SUM(row_count)", "Rows"), limit=100), 12),
    ("r_values", "rejected_rows", "Each rejected value, how many, and the rule it broke",
     agg_table(["source_table", "source_column", "rejected_value", "rule_broken"], [metric("SUM(row_count)", "Rows"), metric("COUNT(DISTINCT patient_key)", "Patients (pseudonyms)")],
               metric("SUM(row_count)", "Rows"), limit=500), 12),
    ("r_rows", "rejected_rows", "The rejected rows (patient and visit shown only as pseudonyms; filter by table, column or rule)",
     raw_table(REJECTED_COLS, "month", limit=1000), 12),
]

DASHBOARDS = [  # (slug, title, charts, rows)
    ("hdw-lineage", "Data Lineage: In vs Out", LINEAGE,
     [["note"], ["l_out", "l_in", "l_chg"], ["l_tables"], ["l_edges"], ["l_colsum"], ["l_cols"], ["l_changes"], ["l_hist"]]),
    ("hdw-rejected", "Rejected Data: table, column, value, rule", REJECTED,
     [["note"], ["r_total", "r_out", "r_kept"], ["r_by_rule"], ["r_values"], ["r_rows"]]),
    ("hdw-held-back", "Held-back Data", HELD,
     [["note"], ["h_total", "h_lab", "h_kept"], ["h_reason"], ["h_values"], ["h_value_test"], ["h_tests"], ["h_month"], ["h_other"]]),
    ("hdw-pipeline", "Pipeline and Validation", PIPELINE,
     [["note"], ["p_pass", "p_fail", "p_warn", "p_rows"], ["p_status", "p_hist"], ["p_failing"], ["p_outcome", "p_warnonly"], ["p_ingest", "p_held"], ["p_rules"]]),
    ("hdw-overview", "Health Overview", OVERVIEW,
     [["note"], ["adm", "deny", "net", "sales"], ["adm_line", "los"], ["noshow", "payer"], ["pnl", "cat"], ["spend", "vendors"]]),
    ("hdw-costs-insurance", "Costs and Insurance", COSTS,
     [["note"], ["charges", "preauth_rate", "limit_used"], ["by_cat", "per_stay"], ["decisions", "insurer_rate"], ["benefits"]]),
    ("hdw-clinical-services", "Clinical Services", CLINICAL,
     [["note"], ["tests", "theatre_cancel", "occupancy"], ["orders", "turnaround"], ["bookings", "beds"], ["top_tests"]]),
    ("hdw-pharmacy", "Pharmacy", PHARMACY,
     [["note"], ["fill", "value", "stockouts"], ["fill_line", "outcome"], ["short", "top_value"]]),
    ("hdw-operations", "Operations", OPERATIONS,
     [["note"], ["util_cost", "shift_fill", "overdue"], ["util_line", "staff_line"], ["assets"]]),
]
# Health Overview stays with the roles it always had.
DASHBOARD_ROLES = {"hdw-overview": ["hdw_executive", "hdw_finance"], "hdw-pipeline": [], "hdw-held-back": [], "hdw-lineage": [], "hdw-rejected": []}

with app.app_context():
    from superset import db, security_manager
    from superset.connectors.sqla.models import SqlaTable
    from superset.models.core import Database
    from superset.models.dashboard import Dashboard
    from superset.models.slice import Slice

    database = db.session.query(Database).filter_by(database_name="HDW mart").one_or_none()
    if database is None:
        print("dashboards: the 'HDW mart' connection is missing (HDW_BI_PASSWORD unset); skipped")
        raise SystemExit(0)

    tables: dict[str, SqlaTable] = {}
    for view, (dttm, _) in VIEWS.items():
        t = db.session.query(SqlaTable).filter_by(database_id=database.id, schema="mart", table_name=view).one_or_none()
        if t is None:
            t = SqlaTable(table_name=view, schema="mart", database=database)
            db.session.add(t)
            db.session.flush()
        t.fetch_metadata()
        t.main_dttm_col = dttm
        tables[view] = t
    db.session.flush()

    for role_name in ROLE_DOMAINS:
        role = security_manager.find_role(role_name) or security_manager.add_role(role_name)
        for view in sorted(readable(role_name)):
            pv = security_manager.add_permission_view_menu("datasource_access", tables[view].get_perm())
            security_manager.add_permission_role(role, pv)

    for slug, title, charts, rows in DASHBOARDS:
        old = db.session.query(Dashboard).filter_by(slug=slug).one_or_none()
        if old is not None:
            for s in list(old.slices):
                db.session.delete(s)
            db.session.delete(old)
            db.session.flush()

        slices = {}
        for key, view, chart_title, params, _ in charts:
            params = {**params, "datasource": f"{tables[view].id}__table"}
            s = Slice(slice_name=chart_title, viz_type=params["viz_type"], datasource_type="table",
                      datasource_id=tables[view].id, params=json.dumps(params))
            db.session.add(s)
            slices[key] = s
        db.session.flush()

        pos = {"DASHBOARD_VERSION_KEY": "v2",
               "ROOT_ID": {"type": "ROOT", "id": "ROOT_ID", "children": ["GRID_ID"]},
               "GRID_ID": {"type": "GRID", "id": "GRID_ID", "children": [], "parents": ["ROOT_ID"]},
               "HEADER_ID": {"type": "HEADER", "id": "HEADER_ID", "meta": {"text": title}}}
        widths = {k: w for k, _, _, _, w in charts}
        for i, row in enumerate(rows, 1):
            rid = f"ROW-{i}"
            pos["GRID_ID"]["children"].append(rid)
            pos[rid] = {"type": "ROW", "id": rid, "children": [], "parents": ["ROOT_ID", "GRID_ID"],
                        "meta": {"background": "BACKGROUND_TRANSPARENT"}}
            for key in row:
                if key == "note":
                    cid = "MARKDOWN-note"
                    pos[cid] = {"type": "MARKDOWN", "id": cid, "children": [], "parents": ["ROOT_ID", "GRID_ID", rid],
                                "meta": {"width": 12, "height": 12, "code": REJECTED_NOTE if slug == "hdw-rejected" else NOTE}}
                else:
                    cid = f"CHART-{key}"
                    pos[cid] = {"type": "CHART", "id": cid, "children": [], "parents": ["ROOT_ID", "GRID_ID", rid],
                                "meta": {"width": widths[key], "height": 22 if widths[key] <= 4 else 50,
                                         "chartId": slices[key].id, "sliceName": slices[key].slice_name}}
                pos[rid]["children"].append(cid)

        views = {view for _, view, _, _, _ in charts}
        roles = DASHBOARD_ROLES.get(slug) or [r for r in ROLE_DOMAINS if views <= readable(r)]
        dash = Dashboard(dashboard_title=title, slug=slug, published=True, position_json=json.dumps(pos),
                         json_metadata=json.dumps({"refresh_frequency": 0, "color_scheme": "supersetColors"}))
        dash.slices = list(slices.values())
        dash.roles = [security_manager.find_role(r) for r in roles]
        db.session.add(dash)
        db.session.commit()
        print(f"dashboards: '{title}' created with {len(slices)} charts for {', '.join(roles)} at /superset/dashboard/{slug}/")
