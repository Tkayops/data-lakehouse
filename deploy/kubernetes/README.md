# The Data Lakehouse on Kubernetes

Manifests for the core of the platform on a Kubernetes cluster: the warehouse, Kafka with change capture, the raw
archive, the access policy, the Data API and its gateway, and Keycloak. They run the same images, migrations, policy
and gateway configuration as the laptop stack (`docker compose`); what compose does with containers, a volume and a
script, these do with operators. Written 19 November 2026 and checked by `validate.sh` (strict, against each
operator's CRDs at the versions below). **Not yet applied to a real cluster**: the first install is the test.

| Compose | Kubernetes | Version |
|---|---|---|
| `warehouse`, `warehouse-replica`, `backup` | CloudNativePG `Cluster` warehouse: 3 instances, 1 synchronous standby, Barman Cloud plugin backups (WAL continuously, base nightly, 30 days) | CloudNativePG 1.30.1, plugin 0.15.1, PostgreSQL 18.6 (`standard` image: pgAudit) |
| `migrate` | Job `hdw-migrate` (image from `db/migrate.Dockerfile`) | |
| `kafka` (`compose.kafka-cluster.yml`) | Strimzi `Kafka` hdw: 3 KRaft nodes, replication 3, 2 in sync | Strimzi 1.3.1, Kafka 4.3.2 (Strimzi's newest; compose runs 4.4.0) |
| `connect` and `pipeline/connect/*.json` | Strimzi `KafkaConnect` (builds its image with Debezium 3.7.0, checksum-pinned) and three `KafkaConnector`s | Debezium 3.7.0 |
| `archiver`, `api`, `opa`, `valkey`, `apisix` | Deployments (`base/apps.yaml`) | the repository's images |
| `keycloak`, `meta-db`, `keycloak-sync` | Keycloak operator `Keycloak`, its own CloudNativePG database, a `KeycloakRealmImport` rendered by `render_realm.py` | Keycloak 26.8.2 |
| `.env`, OpenBao | External Secrets Operator: `SecretStore` openbao, one `ExternalSecret` per user of the secrets | External Secrets 2.14.0 |
| ports on 127.0.0.1 | Ingress (two hosts, TLS) and default-deny network policies | |

Not in these manifests, installed from their own Helm charts or operators and pointed at the services here: Airflow
(runs dbt; the official chart, with `orchestration/` as its DAGs), Superset, MLflow, JupyterHub (Zero to JupyterHub),
Prometheus, Grafana and Alertmanager (kube-prometheus-stack; load `monitoring/prometheus/rules/hdw.rules.yml` as a
PrometheusRule), OpenSearch and Fluent Bit, the HAPI FHIR exchange server, NiFi, the OCR worker, and object storage
(the hospital's S3 service, or SeaweedFS). The realm's redirect URIs for Superset, JupyterHub and MLflow assume they are
served on the data host; change them in `render_realm.py` if they get their own.

## What the cluster needs first

1. Kubernetes 1.32 or newer (Strimzi 1.3.1), a default StorageClass, and one that offers ReadWriteMany for the API's
   export files (or run one API replica).
2. The operators, at these versions:
   - CloudNativePG 1.30.1: `kubectl apply --server-side -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.30.1/releases/cnpg-1.30.1.yaml`
   - cert-manager (the Barman Cloud plugin needs it), then the plugin 0.15.1: `kubectl apply -f https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.15.1/manifest.yaml`
   - Strimzi 1.3.1, watching namespace `hdw`: `strimzi-cluster-operator-1.3.1.yaml` from its release, namespace set to `hdw`
   - External Secrets 2.14.0 (Helm chart `external-secrets`, version 2.14.0)
   - Keycloak operator 26.8.2 in namespace `hdw`: the CRDs and `kubernetes.yml` from `keycloak/keycloak-k8s-resources` at tag 26.8.2
   - an ingress controller (the manifests use class `nginx`, namespace `ingress-nginx`)
3. OpenBao, reachable as `https://openbao.hdw-vault.svc:8200` (or change `base/secrets.yaml`), its CA in ConfigMap
   `openbao-ca` (key `ca.crt`) in namespace `hdw`, and `.env` imported (`scripts/bao.sh import`). Then let the
   cluster read it:
   ```bash
   bao auth enable kubernetes
   bao write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc
   printf 'path "hdw/data/env" { capabilities = ["read"] }\n' | bao policy write hdw-eso -
   bao write auth/kubernetes/role/hdw-eso bound_service_account_names=external-secrets \
       bound_service_account_namespaces=hdw policies=hdw-eso ttl=1h
   ```
4. A registry the cluster pulls from, with push credentials in Secret `registry-push` (for the Kafka Connect build),
   and the images built and pushed:
   ```bash
   R=registry.hospital.example/hdw V=1.0.0
   docker build -t $R/api:$V api && docker build -t $R/archiver:$V pipeline/archiver
   docker build -t $R/opa:$V policy && docker build -f db/migrate.Dockerfile -t $R/migrate:$V db
   docker build -t $R/apisix:3.19.0-patched gateway/apisix
   for i in api:$V archiver:$V opa:$V migrate:$V apisix:3.19.0-patched; do docker push $R/$i; done
   ```
5. The TLS certificate for both hosts in Secret `hdw-tls`, and the source EHR database reachable from the cluster
   with logical replication, publication `dbz_publication` and the `debezium` login (as `source-demo/init` sets up).

## Install

Edit the values marked `EDIT` in `overlays/production/kustomization.yaml` (registry, versions, host names, object
storage, the EHR database, the Afya app's origin, sizes), render the realm for your host, check, apply:

```bash
python3 deploy/kubernetes/render_realm.py --host data.hospital.example --afya-origin https://app.afya.example \
    > deploy/kubernetes/overlays/production/keycloak-realm.yaml
sh deploy/kubernetes/validate.sh
kubectl apply -k deploy/kubernetes/overlays/production
kubectl -n hdw wait --for=condition=Ready cluster/warehouse --timeout=15m
kubectl -n hdw wait --for=condition=complete job/hdw-migrate --timeout=10m
```

The migrations Job waits for the warehouse by failing and retrying (`backoffLimit`). After each release:
`kubectl -n hdw delete job hdw-migrate --ignore-not-found` and apply again. dbt runs from Airflow, as on the laptop.

## How it differs from the laptop

- **Every connection to a database is TLS** and checks the server's name (`sslmode=verify-full` against
  CloudNativePG's CA, Secret `warehouse-ca`), and the warehouse refuses anything else (`pg_hba`). Keycloak's database
  connection is encrypted but not name-checked (`sslmode=require`).
- **No dev users, no password grant, a one-time code for everyone**: the realm is rendered that way, as real-data
  mode does to the laptop realm.
- **The API accepts Keycloak tokens only** (`AUTH_MODE=oidc`).
- **Secrets never sit in the manifests or in Git**: each Secret is filled from OpenBao and holds only what its pods
  use (the API never sees the superuser password; the archiver never sees the column key).
- **Pods are locked down** (namespace under the `restricted` Pod Security Standard): not root, no privilege
  escalation, no capabilities, read-only root filesystems (APISIX excepted: nginx writes under its prefix), no
  service-account tokens.
- **Only listed callers reach each service** (default-deny network policies): the ingress reaches the gateway and
  Keycloak; the gateway the API; the API OPA and Valkey; the API, archiver, Connect and the migrations the warehouse.
- **High availability**: three warehouse instances on different nodes with a synchronous standby, three Kafka nodes,
  two of the API, gateway, OPA, Connect and Keycloak.

## Open before the first install

- Partner mutual TLS: on the laptop the TLS proxy checks partner certificates (port 9445). On Kubernetes the ingress
  must do it (ingress-nginx `auth-tls-*` annotations on a partner host, passing the verified subject to APISIX), or
  `HDW_PARTNER_MTLS` set to `off` until it does. Not written yet.
- A second site: a CloudNativePG replica cluster fed from the WAL archive.
- Kafka 4.4 once Strimzi supports it; until then the cluster runs 4.3.2.
- The services listed above as installed from their own charts.
