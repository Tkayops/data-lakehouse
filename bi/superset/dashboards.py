"""Creates the "Health Overview" dashboard from the de-identified mart views. Idempotent; runs after bootstrap.py.

Dataset access per Superset role mirrors the policy layer's aggregate rules (policy/hdw/data.json):
a role sees a mart view only if its Keycloak role has some access to that view's source domain.
"""
from __future__ import annotations

import json

from superset.app import create_app

app = create_app()

VIEWS = ["inpatient_monthly", "outpatient_monthly", "claims_monthly", "finance_monthly", "sales_monthly", "procurement_monthly"]
ACCESS = {
    "hdw_executive": VIEWS,
    "hdw_finance": VIEWS,
    "hdw_sales": ["outpatient_monthly", "finance_monthly", "sales_monthly"],
    "hdw_procurement": ["inpatient_monthly", "outpatient_monthly", "finance_monthly", "procurement_monthly"],
}
LAST_12 = {"expressionType": "SQL", "clause": "WHERE", "sqlExpression": "month >= date_trunc('month', now()) - interval '12 months'"}
LAST_24 = {"expressionType": "SQL", "clause": "WHERE", "sqlExpression": "month >= date_trunc('month', now()) - interval '24 months'"}


def metric(sql: str, label: str) -> dict:
    return {"expressionType": "SQL", "sqlExpression": sql, "label": label, "optionName": "m_" + label.lower().replace(" ", "_")}


def big_number(label, sql, sub, fmt="SMART_NUMBER"):
    return {"viz_type": "big_number_total", "metric": metric(sql, label), "subheader": sub, "y_axis_format": fmt,
            "adhoc_filters": [LAST_12], "time_range": "No filter"}


def series(viz, metrics, groupby=None, fmt="SMART_NUMBER", x="month", stack=False):
    p = {"viz_type": viz, "x_axis": x, "metrics": metrics, "groupby": groupby or [], "adhoc_filters": [LAST_24],
         "time_range": "No filter", "row_limit": 10000, "show_legend": True, "rich_tooltip": True, "y_axis_format": fmt,
         "truncate_metric": True}
    if x == "month":
        p["time_grain_sqla"] = "P1M"
    if stack:
        p["stack"] = "Stack"
    return p


CHARTS = [  # (key, view, title, params, width)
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
     series("echarts_timeseries_bar", [metric("ROUND(SUM(denial_rate_pct * claims) / NULLIF(SUM(CASE WHEN denial_rate_pct IS NOT NULL THEN claims END), 0), 1)", "Denial rate %")], x="payer_name", fmt=",.1f"), 6),
    ("pnl", "finance_monthly", "Revenue, expenses and collections",
     series("echarts_timeseries_line", [metric("SUM(revenue)", "Revenue"), metric("SUM(expenses)", "Expenses"), metric("SUM(collections)", "Cash collected")]), 6),
    ("cat", "sales_monthly", "Sales revenue by product category",
     series("echarts_timeseries_bar", [metric("SUM(revenue)", "Revenue")], ["product_category"], stack=True), 6),
    ("spend", "procurement_monthly", "Procurement spend by facility",
     series("echarts_timeseries_bar", [metric("SUM(spend)", "Spend")], ["facility_id"], stack=True), 6),
    ("vendors", "procurement_monthly", "Top vendors by spend",
     {"viz_type": "table", "query_mode": "aggregate", "groupby": ["vendor_name"],
      "metrics": [metric("SUM(spend)", "Spend"), metric("ROUND(AVG(avg_lead_time_days), 1)", "Avg lead time (days)")],
      "timeseries_limit_metric": metric("SUM(spend)", "Spend"), "order_desc": True, "row_limit": 10,
      "adhoc_filters": [LAST_12], "time_range": "No filter"}, 6),
]
NOTE = ("**De-identified aggregates.** Figures come from the `mart` views; counts under 5 are hidden. "
        "Row-level detail is available only through the Data API, subject to policy and audit.")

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
    for view in VIEWS:
        t = db.session.query(SqlaTable).filter_by(database_id=database.id, schema="mart", table_name=view).one_or_none()
        if t is None:
            t = SqlaTable(table_name=view, schema="mart", database=database)
            db.session.add(t)
            db.session.flush()
        t.fetch_metadata()
        t.main_dttm_col = "month"
        tables[view] = t
    db.session.flush()

    for role_name, views in ACCESS.items():
        role = security_manager.find_role(role_name) or security_manager.add_role(role_name)
        for view in views:
            pv = security_manager.add_permission_view_menu("datasource_access", tables[view].get_perm())
            security_manager.add_permission_role(role, pv)

    old = db.session.query(Dashboard).filter_by(slug="hdw-overview").one_or_none()
    if old is not None:
        for s in list(old.slices):
            db.session.delete(s)
        db.session.delete(old)
        db.session.flush()

    slices = {}
    for key, view, title, params, _ in CHARTS:
        params = {**params, "datasource": f"{tables[view].id}__table"}
        s = Slice(slice_name=title, viz_type=params["viz_type"], datasource_type="table",
                  datasource_id=tables[view].id, params=json.dumps(params))
        db.session.add(s)
        slices[key] = s
    db.session.flush()

    pos = {"DASHBOARD_VERSION_KEY": "v2",
           "ROOT_ID": {"type": "ROOT", "id": "ROOT_ID", "children": ["GRID_ID"]},
           "GRID_ID": {"type": "GRID", "id": "GRID_ID", "children": [], "parents": ["ROOT_ID"]},
           "HEADER_ID": {"type": "HEADER", "id": "HEADER_ID", "meta": {"text": "Health Overview"}}}
    rows = [["note"], ["adm", "deny", "net", "sales"], ["adm_line", "los"], ["noshow", "payer"], ["pnl", "cat"], ["spend", "vendors"]]
    widths = {k: w for k, _, _, _, w in CHARTS}
    for i, row in enumerate(rows, 1):
        rid = f"ROW-{i}"
        pos["GRID_ID"]["children"].append(rid)
        pos[rid] = {"type": "ROW", "id": rid, "children": [], "parents": ["ROOT_ID", "GRID_ID"],
                    "meta": {"background": "BACKGROUND_TRANSPARENT"}}
        for key in row:
            if key == "note":
                cid = "MARKDOWN-note"
                pos[cid] = {"type": "MARKDOWN", "id": cid, "children": [], "parents": ["ROOT_ID", "GRID_ID", rid],
                            "meta": {"width": 12, "height": 12, "code": NOTE}}
            else:
                cid = f"CHART-{key}"
                pos[cid] = {"type": "CHART", "id": cid, "children": [], "parents": ["ROOT_ID", "GRID_ID", rid],
                            "meta": {"width": widths[key], "height": 22 if widths[key] == 3 else 50,
                                     "chartId": slices[key].id, "sliceName": slices[key].slice_name}}
            pos[rid]["children"].append(cid)

    dash = Dashboard(dashboard_title="Health Overview", slug="hdw-overview", published=True,
                     position_json=json.dumps(pos), json_metadata=json.dumps({"refresh_frequency": 0, "color_scheme": "supersetColors"}))
    dash.slices = list(slices.values())
    dash.roles = [security_manager.find_role("hdw_executive"), security_manager.find_role("hdw_finance")]
    db.session.add(dash)
    db.session.commit()
    print(f"dashboards: 'Health Overview' created with {len(slices)} charts at /superset/dashboard/hdw-overview/")
