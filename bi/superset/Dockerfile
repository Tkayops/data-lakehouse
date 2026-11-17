# Superset image for the HDW BI profile.
# The official apache/superset image is "lean": it ships without the Postgres driver (needed for
# both the meta-db metadata store and the warehouse) and without Authlib (needed for OAuth login).
FROM apache/superset:6.1.0

ARG PSYCOPG2_VERSION=2.9.9
ARG AUTHLIB_VERSION=1.9.0

USER root
# Security fixes from the image scan (docs/image-scan.md, 17 Nov 2026): Debian package updates, and the Python
# packages with fixed versions (PyJWT, certifi, Brotli, Authlib, uv), each released at least two weeks ago. Pillow's
# only fixed release (13.0.0) needs Python 3.11 and Superset 6.1 runs 3.10: accepted until Superset moves.
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/* \
 && uv pip install --no-cache --system "uv==0.13.4" \
 && uv pip install --no-cache --python /app/.venv/bin/python \
      "psycopg2-binary==${PSYCOPG2_VERSION}" \
      "Authlib==${AUTHLIB_VERSION}" \
      "PyJWT==2.14.0" "certifi==2026.10.18" "Brotli==1.2.1"
USER superset
