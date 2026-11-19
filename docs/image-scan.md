# Image vulnerability scan

Trivy 0.76.1, 19 November 2026, HIGH and CRITICAL only (`scripts/scan-images.sh`). "Fixable" means a fixed version of the package exists.

| Image | Critical (fixable) | High (fixable) |
|---|---|---|
| `axllent/mailpit:v1.33.0` | 0 (0) | 0 (0) |
| `burningalchemist/sql_exporter:0.24.12` | 0 (0) | 2 (2) |
| `chrislusf/seaweedfs:4.52` | 0 (0) | 1 (1) |
| `danielqsj/kafka-exporter:v1.11.0` | 0 (0) | 1 (1) |
| `grafana/grafana:12.4.14` | 0 (0) | 4 (4) |
| `hapiproject/hapi:v8.12.0-2` | 4 (4) | 25 (17) |
| `hdw-api` | 0 (0) | 48 (1) |
| `hdw-archiver` | 0 (0) | 48 (1) |
| `hdw-dbt` | 0 (0) | 48 (1) |
| `hdw-exchange-load` | 0 (0) | 48 (1) |
| `hdw-keycloak-sync` | 0 (0) | 48 (1) |
| `hdw/airflow:3.3.2-dbt` | 6 (1) | 287 (68) |
| `hdw/apisix:3.19.0-patched` | 2 (0) | 46 (0) |
| `hdw/fhir-validate:7.0.2` | 0 (0) | 2 (2) |
| `hdw/kafka:4.4.0-patched` | 0 (0) | 3 (3) |
| `hdw/ml-monitor:0.7.23` | 0 (0) | 48 (1) |
| `hdw/mlflow:3.17.2` | 0 (0) | 48 (1) |
| `hdw/nifi:2.12.0` | 3 (0) | 153 (8) |
| `hdw/postgres:18.6-barman` | 2 (1) | 174 (26) |
| `hdw/superset:6.1.0-oidc` | 7 (5) | 254 (65) |
| `hdw/tls-proxy:1.30.5-patched` | 0 (0) | 3 (3) |
| `hdw/workbench:5.4.6` | 0 (0) | 19 (19) |
| `openpolicyagent/opa:1.22.2` | 0 (0) | 1 (1) |
| `postgres:18.6` | 2 (1) | 146 (26) |
| `prom/alertmanager:v0.34.2` | 0 (0) | 2 (2) |
| `prom/prometheus:v3.15.1` | 0 (0) | 2 (2) |
| `prometheuscommunity/postgres-exporter:v0.20.1` | 0 (0) | 19 (19) |
| `quay.io/debezium/connect:3.7.0.Final` | 2 (2) | 37 (37) |
| `quay.io/keycloak/keycloak:26.8.2` | 0 (0) | 6 (1) |
| `valkey/valkey:9.0` | 0 (0) | 49 (3) |

**Total:** 28 critical (14 fixable), 1572 high (317 fixable), in 30 images.

## Critical findings

| Image | ID | Package | Installed | Fixed in | Where |
|---|---|---|---|---|---|
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-111497 | libbrotli1 | 1.1.0-2+b7 | 1.1.0-2+deb13u1 | hapiproject_hapi_v8.12.0-2.tar (debian 13.7) |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-33701 | io.opentelemetry.javaagent:opentelemetry-javaagent | 2.24.0 | 2.26.1 | Java |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-47884 | org.springframework:spring-webmvc | 6.2.19 | 7.0.9 | Java |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-47890 | org.springframework:spring-webmvc | 6.2.19 | 7.0.9 | Java |
| `hdw/airflow:3.3.2-dbt` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2025-7458 | libsqlite3-0 | 3.40.1-2+deb12u2 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2025-7458 | sqlite3 | 3.40.1-2+deb12u2 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-60002 | openssh-client | 1:9.2p1-2+deb12u10 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-6653 | libxml2 | 2.9.14+dfsg-1.3~deb12u6 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | GHSA-6q48-6c7w-9gw2 | certifi | 2026.6.17 | 2026.10.18 | Python |
| `hdw/apisix:3.19.0-patched` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_apisix_3.19.0-patched.tar (debian 12.15) |
| `hdw/apisix:3.19.0-patched` | CVE-2026-6653 | libxml2 | 2.9.14+dfsg-1.3~deb12u6 | no fix yet | hdw_apisix_3.19.0-patched.tar (debian 12.15) |
| `hdw/nifi:2.12.0` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_nifi_2.12.0.tar (debian 12.15) |
| `hdw/nifi:2.12.0` | CVE-2025-7458 | libsqlite3-0 | 3.40.1-2+deb12u2 | no fix yet | hdw_nifi_2.12.0.tar (debian 12.15) |
| `hdw/nifi:2.12.0` | CVE-2026-6653 | libxml2 | 2.9.14+dfsg-1.3~deb12u6 | no fix yet | hdw_nifi_2.12.0.tar (debian 12.15) |
| `hdw/postgres:18.6-barman` | CVE-2025-68121 | stdlib | v1.24.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | gosu |
| `hdw/postgres:18.6-barman` | CVE-2026-6653 | libxml2 | 2.12.7+dfsg+really2.9.14-2.1+deb13u3 | no fix yet | hdw_postgres_18.6-barman.tar (debian 13.7) |
| `hdw/superset:6.1.0-oidc` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2025-7458 | libsqlite3-0 | 3.40.1-2+deb12u2 | no fix yet | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112393 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112398 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112403 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112900 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-96639 | pillow | 11.3.0 | 13.0.0 | Python |
| `postgres:18.6` | CVE-2025-68121 | stdlib | v1.24.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | gosu |
| `postgres:18.6` | CVE-2026-6653 | libxml2 | 2.12.7+dfsg+really2.9.14-2.1+deb13u3 | no fix yet | postgres_18.6.tar (debian 13.7) |
| `quay.io/debezium/connect:3.7.0.Final` | CVE-2026-75595 | io.netty:netty-handler | 4.1.128.Final | 4.2.17.Final, 4.1.137.Final | Java |
| `quay.io/debezium/connect:3.7.0.Final` | CVE-2026-75595 | io.netty:netty-handler | 4.1.133.Final | 4.2.17.Final, 4.1.137.Final | Java |
