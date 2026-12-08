"""Runs every chart's query on every dashboard through Superset, as its read-only BI login, and reports each one:
ok (returns data), EMPTY (no rows, or only empty values) or ERROR. Exits 1 if any chart is not ok.

    docker compose exec superset python /app/pythonpath/check_charts.py
"""
import json
import sys

from superset.app import create_app

app = create_app()
with app.app_context():
    from superset import db
    from superset.models.dashboard import Dashboard

    bad = total = 0
    for d in db.session.query(Dashboard).order_by(Dashboard.id):
        for s in d.slices:
            total += 1
            p = json.loads(s.params)
            if p.get("query_mode") == "raw":  # a plain table of columns: just read it
                try:
                    r = s.datasource.query({"columns": p["all_columns"], "groupby": [], "metrics": [], "is_timeseries": False,
                                            "row_limit": 5, "filter": [], "extras": {}, "granularity": None,
                                            "from_dttm": None, "to_dttm": None, "orderby": []})
                    n = 0 if r.df is None else len(r.df)
                    status = "ERROR" if r.error_message else ("EMPTY" if n == 0 else "ok")
                except Exception as e:
                    n, status, r = 0, "ERROR", type("R", (), {"error_message": str(e)})()
                bad += status != "ok"
                print(f"{status:5} {d.dashboard_title[:20]:20} {s.slice_name[:55]:55} rows={n} {r.error_message or ''}"[:260])
                continue
            metrics = p.get("metrics") or [p["metric"]]
            cols = list(p.get("groupby") or [])
            if p.get("x_axis"):
                cols = [p["x_axis"]] + cols
            where = " AND ".join("(%s)" % f["sqlExpression"] for f in p.get("adhoc_filters", []))
            q = {"metrics": metrics, "columns": cols, "groupby": cols, "is_timeseries": False, "row_limit": 10000,
                 "filter": [], "extras": {"where": where} if where else {}, "granularity": None,
                 "from_dttm": None, "to_dttm": None, "orderby": []}
            try:
                r = s.datasource.query(q)
            except Exception as e:  # a refused or broken query is a failure, reported with the chart
                bad += 1
                print(f"ERROR {d.dashboard_title[:20]:20} {s.slice_name[:55]:55} {e}"[:260])
                continue
            n = 0 if r.df is None else len(r.df)
            values = [c for c in (r.df.columns if r.df is not None else []) if c not in cols]
            empty = n == 0 or r.df[values].isna().all().all()
            status = "ERROR" if r.error_message else ("EMPTY" if empty else "ok")
            bad += status != "ok"
            print(f"{status:5} {d.dashboard_title[:20]:20} {s.slice_name[:55]:55} rows={n} {r.error_message or ''}"[:260])
    print(f"charts: {total - bad} of {total} return data")
    sys.exit(1 if bad else 0)
