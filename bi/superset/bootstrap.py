"""Idempotent Superset bootstrap, run after `superset db upgrade && superset init` (compose/bi.yml).

1. Creates the empty hdw_* roles that AUTH_ROLES_MAPPING points at.
2. If HDW_BI_PASSWORD is set, registers the warehouse connection "HDW mart" using the hdw_bi
   login, which the database only lets read the `mart` schema.
"""

from __future__ import annotations

import os
from urllib.parse import quote

from superset.app import create_app

app = create_app()

with app.app_context():
    from superset import db, security_manager
    from superset.utils.database import get_or_create_db

    for role_name in app.config.get("HDW_SUPERSET_ROLES", []):
        if security_manager.find_role(role_name) is None:
            security_manager.add_role(role_name)
            print(f"bootstrap: created role {role_name}")

    bi_password = os.environ.get("HDW_BI_PASSWORD", "")
    if bi_password:
        uri = "postgresql+psycopg2://hdw_bi:{pw}@{host}:{port}/{name}".format(
            pw=quote(bi_password, safe=""),
            host=os.environ.get("HDW_MART_HOST", "warehouse"),
            port=os.environ.get("HDW_MART_PORT", "5432"),
            name=os.environ.get("HDW_MART_DB", "hdw"),
        )
        database = get_or_create_db("HDW mart", uri)
        database.allow_dml = False
        database.allow_file_upload = False
        db.session.commit()
        print("bootstrap: database connection 'HDW mart' (login hdw_bi) is registered")
    else:
        print("bootstrap: HDW_BI_PASSWORD not set; add the mart connection in the UI (see README)")

    hb_password = os.environ.get("HDW_HELDBACK_PASSWORD", "")
    if hb_password:
        uri = "postgresql+psycopg2://hdw_heldback:{pw}@{host}:{port}/{name}".format(
            pw=quote(hb_password, safe=""),
            host=os.environ.get("HDW_MART_HOST", "warehouse"),
            port=os.environ.get("HDW_MART_PORT", "5432"),
            name=os.environ.get("HDW_MART_DB", "hdw"),
        )
        database = get_or_create_db("HDW held back", uri)
        database.allow_dml = False
        database.allow_file_upload = False
        db.session.commit()
        print("bootstrap: database connection 'HDW held back' (login hdw_heldback, held_back schema only) is registered")
