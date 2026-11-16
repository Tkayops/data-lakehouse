# Superset image for the HDW BI profile.
# The official apache/superset image is "lean": it ships without the Postgres driver (needed for
# both the meta-db metadata store and the warehouse) and without Authlib (needed for OAuth login).
FROM apache/superset:6.1.0

ARG PSYCOPG2_VERSION=2.9.9
ARG AUTHLIB_VERSION=1.8.0

USER root
RUN uv pip install --no-cache --python /app/.venv/bin/python \
      "psycopg2-binary==${PSYCOPG2_VERSION}" \
      "Authlib==${AUTHLIB_VERSION}"
USER superset
