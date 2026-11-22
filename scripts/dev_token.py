#!/usr/bin/env python3
"""Mints a short-lived HS256 token for local testing (AUTH_MODE=dev only). Production tokens come from Keycloak.

usage: scripts/dev_token.py <role> [--facility F001] [--clearance R] [--org ORG-PAYA] [--scope "user/*.rs hdw/*.read"]
"""
import argparse
import pathlib
import time

import jwt

DEFAULT_SCOPES = {
    "clinician": "user/*.rs", "claims_officer": "user/*.rs hdw/*.read", "finance_analyst": "hdw/*.read",
    "sales_analyst": "hdw/*.read", "procurement_officer": "hdw/*.read", "executive": "hdw/mart.read",
    "data_scientist": "hdw/*.read user/*.rs", "partner": "user/*.rs hdw/claims.read hdw/core.read",
    "auditor": "hdw/audit.read", "data_engineer": "hdw/*.read", "data_steward": "user/*.rs", "access_admin": "openid",
}


def secret() -> str:
    for line in (pathlib.Path(__file__).resolve().parent.parent / ".env").read_text().splitlines():
        if line.startswith("DEV_JWT_SECRET="):
            return line.split("=", 1)[1]
    raise SystemExit("DEV_JWT_SECRET not found in .env")


def mint(role: str, facility=None, clearance="N", org=None, scope=None, sensitivity=None, sub=None) -> str:
    now = int(time.time())
    claims = {"iss": "hdw-dev", "aud": "hdw-api", "sub": sub or f"dev-{role}", "preferred_username": f"dev.{role}",
              "iat": now, "exp": now + 3600, "realm_access": {"roles": [role]},
              "scope": scope or DEFAULT_SCOPES.get(role, ""), "facility_ids": facility or [], "clearance": clearance,
              "sensitivity": sensitivity or []}
    if org:
        claims["org_id"] = org
    return jwt.encode(claims, secret(), algorithm="HS256")


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("role")
    a.add_argument("--facility", action="append")
    a.add_argument("--clearance", default="N")
    a.add_argument("--org")
    a.add_argument("--scope")
    a.add_argument("--sensitivity", action="append")
    o = a.parse_args()
    print(mint(o.role, o.facility, o.clearance, o.org, o.scope, o.sensitivity))
