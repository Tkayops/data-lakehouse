# Image vulnerability scan

Trivy 0.76.1, 17 November 2026, HIGH and CRITICAL only (`scripts/scan-images.sh`). "Fixable" means a fixed version of the package exists.

| Image | Critical (fixable) | High (fixable) |
|---|---|---|
| `apache/apisix:3.19.0-debian` | 5 (3) | 55 (9) |
| `apache/kafka:4.3.2` | 1 (1) | 7 (7) |
| `axllent/mailpit:v1.33.0` | 0 (0) | 0 (0) |
| `chrislusf/seaweedfs:3.97` | 8 (8) | 80 (80) |
| `danielqsj/kafka-exporter:v1.9.0` | 1 (1) | 48 (48) |
| `grafana/grafana:12.1.0` | 15 (15) | 176 (175) |
| `hapiproject/hapi:v8.12.0-2` | 4 (4) | 25 (17) |
| `hdw-api` | 0 (0) | 48 (1) |
| `hdw-archiver` | 0 (0) | 48 (1) |
| `hdw-dbt` | 0 (0) | 48 (1) |
| `hdw-exchange-load` | 0 (0) | 48 (1) |
| `hdw-keycloak-sync` | 0 (0) | 48 (1) |
| `hdw/airflow:3.3.2-dbt` | 23 (18) | 342 (123) |
| `hdw/fhir-validate:7.0.2` | 0 (0) | 2 (2) |
| `hdw/ml-monitor:0.7.23` | 0 (0) | 48 (1) |
| `hdw/mlflow:3.17.2` | 0 (0) | 48 (1) |
| `hdw/postgres:18.6-barman` | 2 (1) | 174 (26) |
| `hdw/superset:6.1.0-oidc` | 18 (16) | 719 (525) |
| `hdw/workbench:5.4.6` | 0 (0) | 19 (19) |
| `nginx:1.30.5-alpine` | 1 (1) | 20 (20) |
| `openpolicyagent/opa:1.22.2` | 0 (0) | 1 (1) |
| `postgres:18.6` | 2 (1) | 146 (26) |
| `prom/alertmanager:v0.34.2` | 0 (0) | 2 (2) |
| `prom/prometheus:v3.5.0` | 4 (4) | 108 (104) |
| `prometheuscommunity/postgres-exporter:v0.17.1` | 1 (1) | 48 (48) |
| `quay.io/debezium/connect:3.7.0.Final` | 2 (2) | 37 (37) |
| `quay.io/keycloak/keycloak:26.8.2` | 0 (0) | 6 (1) |
| `valkey/valkey:9.0` | 0 (0) | 49 (3) |

**Total:** 87 critical (76 fixable), 2400 high (1280 fixable), in 28 images.

## Critical findings

| Image | ID | Package | Installed | Fixed in | Where |
|---|---|---|---|---|---|
| `apache/apisix:3.19.0-debian` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | apache_apisix_3.19.0-debian.tar (debian 12.15) |
| `apache/apisix:3.19.0-debian` | CVE-2026-13221 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | apache_apisix_3.19.0-debian.tar (debian 12.15) |
| `apache/apisix:3.19.0-debian` | CVE-2026-42496 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | apache_apisix_3.19.0-debian.tar (debian 12.15) |
| `apache/apisix:3.19.0-debian` | CVE-2026-6653 | libxml2 | 2.9.14+dfsg-1.3~deb12u6 | no fix yet | apache_apisix_3.19.0-debian.tar (debian 12.15) |
| `apache/apisix:3.19.0-debian` | CVE-2026-8376 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | apache_apisix_3.19.0-debian.tar (debian 12.15) |
| `apache/kafka:4.3.2` | CVE-2026-111497 | brotli-libs | 1.2.0-r1 | 1.2.1-r0 | apache_kafka_4.3.2.tar (alpine 3.24.2) |
| `chrislusf/seaweedfs:3.97` | CVE-2025-68121 | stdlib | v1.24.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | weed |
| `chrislusf/seaweedfs:3.97` | CVE-2026-31789 | libcrypto3 | 3.5.1-r0 | 3.5.6-r0 | chrislusf_seaweedfs_3.97.tar (alpine 3.22.1) |
| `chrislusf/seaweedfs:3.97` | CVE-2026-31789 | libssl3 | 3.5.1-r0 | 3.5.6-r0 | chrislusf_seaweedfs_3.97.tar (alpine 3.22.1) |
| `chrislusf/seaweedfs:3.97` | CVE-2026-33186 | google.golang.org/grpc | v1.75.0 | 1.79.3 | weed |
| `chrislusf/seaweedfs:3.97` | CVE-2026-33815 | github.com/jackc/pgx/v5 | v5.7.5 | 5.9.0 | weed |
| `chrislusf/seaweedfs:3.97` | CVE-2026-33816 | github.com/jackc/pgx/v5 | v5.7.5 | 5.9.0 | weed |
| `chrislusf/seaweedfs:3.97` | CVE-2026-72920 | github.com/seaweedfs/seaweedfs | v0.0.0-20250901063128-76452ab59399 | 0.0.0-20260512171108-5e8f99f40a8a | weed |
| `chrislusf/seaweedfs:3.97` | CVE-2026-73080 | github.com/seaweedfs/seaweedfs | v0.0.0-20250901063128-76452ab59399 | 0.0.0-20260512171120-69da20bdaec9 | weed |
| `danielqsj/kafka-exporter:v1.9.0` | CVE-2025-68121 | stdlib | v1.24.0 | 1.24.13, 1.25.7, 1.26.0-rc.3 | kafka_exporter |
| `grafana/grafana:12.1.0` | CVE-2018-15727 | github.com/grafana/grafana | v0.0.0-20250718201843-ccd7b6ce7ea6+dirty | 4.6.4, 5.2.3 | grafana-cli |
| `grafana/grafana:12.1.0` | CVE-2018-15727 | github.com/grafana/grafana | v0.0.0-20250718201843-ccd7b6ce7ea6+dirty | 4.6.4, 5.2.3 | grafana-server |
| `grafana/grafana:12.1.0` | CVE-2023-3128 | github.com/grafana/grafana | v0.0.0-20250718201843-ccd7b6ce7ea6+dirty | 9.4.13, 9.3.16, 9.2.20, 8.5.27 | grafana-cli |
| `grafana/grafana:12.1.0` | CVE-2023-3128 | github.com/grafana/grafana | v0.0.0-20250718201843-ccd7b6ce7ea6+dirty | 9.4.13, 9.3.16, 9.2.20, 8.5.27 | grafana-server |
| `grafana/grafana:12.1.0` | CVE-2025-41115 | github.com/grafana/grafana | 12.1.0 | 12.0.7, 12.1.4, 12.2.2, 1.9.2-0.20251106142618-ca5d89812015 | grafana |
| `grafana/grafana:12.1.0` | CVE-2025-68121 | stdlib | v1.24.4 | 1.24.13, 1.25.7, 1.26.0-rc.3 | grafana |
| `grafana/grafana:12.1.0` | CVE-2025-68121 | stdlib | v1.24.4 | 1.24.13, 1.25.7, 1.26.0-rc.3 | grafana-cli |
| `grafana/grafana:12.1.0` | CVE-2025-68121 | stdlib | v1.24.4 | 1.24.13, 1.25.7, 1.26.0-rc.3 | grafana-server |
| `grafana/grafana:12.1.0` | CVE-2026-111497 | brotli-libs | 1.1.0-r2 | 1.1.1-r0 | grafana_grafana_12.1.0.tar (alpine 3.21.3) |
| `grafana/grafana:12.1.0` | CVE-2026-31789 | libcrypto3 | 3.3.3-r0 | 3.3.7-r0 | grafana_grafana_12.1.0.tar (alpine 3.21.3) |
| `grafana/grafana:12.1.0` | CVE-2026-31789 | libssl3 | 3.3.3-r0 | 3.3.7-r0 | grafana_grafana_12.1.0.tar (alpine 3.21.3) |
| `grafana/grafana:12.1.0` | CVE-2026-33186 | google.golang.org/grpc | v1.73.0 | 1.79.3 | grafana |
| `grafana/grafana:12.1.0` | CVE-2026-33815 | github.com/jackc/pgx/v5 | v5.7.5 | 5.9.0 | grafana |
| `grafana/grafana:12.1.0` | CVE-2026-33816 | github.com/jackc/pgx/v5 | v5.7.5 | 5.9.0 | grafana |
| `grafana/grafana:12.1.0` | GHSA-r277-6w6q-xmqw | github.com/getkin/kin-openapi | v0.132.0 | 0.144.0 | grafana |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-111497 | libbrotli1 | 1.1.0-2+b7 | 1.1.0-2+deb13u1 | hapiproject_hapi_v8.12.0-2.tar (debian 13.7) |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-33701 | io.opentelemetry.javaagent:opentelemetry-javaagent | 2.24.0 | 2.26.1 | Java |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-47884 | org.springframework:spring-webmvc | 6.2.19 | 7.0.9 | Java |
| `hapiproject/hapi:v8.12.0-2` | CVE-2026-47890 | org.springframework:spring-webmvc | 6.2.19 | 7.0.9 | Java |
| `hdw/airflow:3.3.2-dbt` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2025-7458 | libsqlite3-0 | 3.40.1-2+deb12u2 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2025-7458 | sqlite3 | 3.40.1-2+deb12u2 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-111497 | libbrotli1 | 1.0.9-2+b6 | 1.0.9-2+deb12u1 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-13221 | libperl5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-13221 | perl | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-13221 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-13221 | perl-modules-5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-42496 | libperl5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-42496 | perl | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-42496 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-42496 | perl-modules-5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-60002 | openssh-client | 1:9.2p1-2+deb12u10 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-6653 | libxml2 | 2.9.14+dfsg-1.3~deb12u6 | no fix yet | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-8376 | libperl5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-8376 | perl | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-8376 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-8376 | perl-modules-5.36 | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_airflow_3.3.2-dbt.tar (debian 12.15) |
| `hdw/airflow:3.3.2-dbt` | CVE-2026-96760 | Authlib | 1.8.0 | 1.9.0 | Python |
| `hdw/airflow:3.3.2-dbt` | GHSA-6q48-6c7w-9gw2 | certifi | 2026.6.17 | 2026.10.18 | Python |
| `hdw/airflow:3.3.2-dbt` | GHSA-6q48-6c7w-9gw2 | certifi | 2026.7.22 | 2026.10.18 | Python |
| `hdw/airflow:3.3.2-dbt` | GHSA-hq85-5cpj-mr62 | uv | 0.12.10 | 0.13.4 | Python |
| `hdw/airflow:3.3.2-dbt` | GHSA-hq85-5cpj-mr62 | uv | 0.12.15 | 0.13.4 | Python |
| `hdw/postgres:18.6-barman` | CVE-2025-68121 | stdlib | v1.24.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | gosu |
| `hdw/postgres:18.6-barman` | CVE-2026-6653 | libxml2 | 2.12.7+dfsg+really2.9.14-2.1+deb13u3 | no fix yet | hdw_postgres_18.6-barman.tar (debian 13.7) |
| `hdw/superset:6.1.0-oidc` | CVE-2023-45853 | zlib1g | 1:1.2.13.dfsg-1 | no fix yet | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2025-7458 | libsqlite3-0 | 3.40.1-2+deb12u2 | no fix yet | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-102268 | PyJWT | 2.10.1 | 2.14.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-111497 | brotli | 1.2.0 | 1.2.1 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-111497 | libbrotli1 | 1.0.9-2+b6 | 1.0.9-2+deb12u1 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112393 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112398 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112403 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-112900 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-13221 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-42496 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-8376 | perl-base | 5.36.0-7+deb12u3 | 5.36.0-7+deb12u4 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-96639 | pillow | 11.3.0 | 13.0.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-96760 | Authlib | 1.8.0 | 1.9.0 | Python |
| `hdw/superset:6.1.0-oidc` | CVE-2026-98432 | linux-libc-dev | 6.1.180-1 | 6.1.190-1 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | CVE-2026-99083 | linux-libc-dev | 6.1.180-1 | 6.1.192-1 | hdw_superset_6.1.0-oidc.tar (debian 12.15) |
| `hdw/superset:6.1.0-oidc` | GHSA-6q48-6c7w-9gw2 | certifi | 2025.6.15 | 2026.10.18 | Python |
| `hdw/superset:6.1.0-oidc` | GHSA-hq85-5cpj-mr62 | uv | 0.12.10 | 0.13.4 | Python |
| `nginx:1.30.5-alpine` | CVE-2026-111497 | brotli-libs | 1.2.0-r1 | 1.2.1-r0 | nginx_1.30.5-alpine.tar (alpine 3.24.2) |
| `postgres:18.6` | CVE-2025-68121 | stdlib | v1.24.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | gosu |
| `postgres:18.6` | CVE-2026-6653 | libxml2 | 2.12.7+dfsg+really2.9.14-2.1+deb13u3 | no fix yet | postgres_18.6.tar (debian 13.7) |
| `prom/prometheus:v3.5.0` | CVE-2025-68121 | stdlib | v1.24.5 | 1.24.13, 1.25.7, 1.26.0-rc.3 | prometheus |
| `prom/prometheus:v3.5.0` | CVE-2025-68121 | stdlib | v1.24.5 | 1.24.13, 1.25.7, 1.26.0-rc.3 | promtool |
| `prom/prometheus:v3.5.0` | CVE-2026-33186 | google.golang.org/grpc | v1.73.0 | 1.79.3 | prometheus |
| `prom/prometheus:v3.5.0` | CVE-2026-33186 | google.golang.org/grpc | v1.73.0 | 1.79.3 | promtool |
| `prometheuscommunity/postgres-exporter:v0.17.1` | CVE-2025-68121 | stdlib | v1.23.6 | 1.24.13, 1.25.7, 1.26.0-rc.3 | postgres_exporter |
| `quay.io/debezium/connect:3.7.0.Final` | CVE-2026-75595 | io.netty:netty-handler | 4.1.128.Final | 4.2.17.Final, 4.1.137.Final | Java |
| `quay.io/debezium/connect:3.7.0.Final` | CVE-2026-75595 | io.netty:netty-handler | 4.1.133.Final | 4.2.17.Final, 4.1.137.Final | Java |
