# ML layer (phase 2)

De-identified training data in the warehouse, a notebook workbench, experiment tracking and a model registry, and
the first model: 30-day readmission risk at discharge.

| Path | What it is |
|---|---|
| `../pipeline/dbt/models/ml/` | The ML zone (schema `ml`): `readmission_features`, `readmission_cohort_flow`. Checks in `../pipeline/dbt/tests/ml/`. |
| `../db/migrations/013_ml_zone.sql` | Schema `ml`; login `hdw_ml` limited to `ml` and `mart`, read-only by default; pseudonymous stay keys. |
| `../compose/ml.yml` | MLflow, JupyterHub and the training job, on their own network `hdw-ml`. |
| `jupyterhub/jupyterhub_config.py` | Sign-in (Keycloak in `oidc` mode, one dev account otherwise), notebook servers, idle culling. |
| `workbench/` | One image for JupyterHub, notebooks and training jobs, so both run the same library versions. |
| `mlflow/` | The MLflow server image. Metadata in meta-db, artifacts in object storage (bucket `hdw-mlflow`). |
| `lib/hdw_ml.py` | `read_sql(...)`: query the warehouse as `hdw_ml` from a notebook or a job. |
| `readmission/train.py` | Trains, evaluates, writes the model card and registers `readmission_30d` as `candidate`. |
| `readmission/approve.py` | The human approval step (service `ml-approve`): copies a reviewed version into `readmission_30d_production` as `champion` and records who and why. |
| `mlflow/bootstrap_users.py` | MLflow users and permissions (service `mlflow-init`): `trainer`, `approver`, `scientist`. |
| `notebooks/` | Example notebooks, copied into each user's home on first start. |
| `tests/e2e_workbench.py` | Signs in, runs the example notebook in a real kernel, and checks access and network isolation. |

## Run it

```bash
COMPOSE_PROFILES=core,pipeline,ml docker compose up -d        # MLflow on :5000, JupyterHub on :8888
docker compose --profile core --profile tools run --rm dbt build --selector ml       # rebuild the ML zone now
COMPOSE_PROFILES=core,ml,ml-jobs docker compose run --rm ml-train                    # train and register
docker compose exec -T jupyterhub python3 - < ml/tests/e2e_workbench.py              # end-to-end check
```

Airflow rebuilds the ML zone after every successful 15-minute warehouse build (task `ml_features`). It never
blocks a publish. Dev sign-in to JupyterHub: user `scientist`, password `JUPYTERHUB_DEV_PASSWORD` in `.env`.

## Rules the ML zone follows

- **De-identified.** Research IDs and stay keys (keyed hashes only the warehouse can reverse) instead of patient and
  encounter IDs; ages top-coded at 90; discharge month instead of dates; no names, contact details or free text.
- **Consent.** Patients with an active refusal covering research (FHIR Consent, purpose HRESCH) are left out entirely.
  The rule is evaluated on every rebuild, so a withdrawal takes effect within 15 minutes.
- **Sensitivity.** Stays and patients with a confidentiality or sensitivity label (HIV, mental health, substance use)
  are left out, as the `data_scientist` role sees them through the API. Sensitive diagnosis codes are also
  removed from every other stay (dbt var `ml_sensitive_icd10`).
- **Point in time.** Every feature uses only data recorded by the moment of discharge, and a label counts as complete
  only once 30 days of later admissions have arrived.
- **Small cells.** Aggregate counts under 5 are suppressed, in the cohort table and in the model card.

## Isolation

Notebooks and training jobs run on the `hdw-ml` network. From there the warehouse (as `hdw_ml`), MLflow and Keycloak
are reachable; Kafka (identifiable change events), the API, OPA, object storage, Kafka Connect, meta-db and the
source systems are not. Artifacts travel through the MLflow server in both directions, so no notebook ever holds a
storage key. MLflow's own storage key can read and write only its bucket.

## Model approval

Training registers each version of `readmission_30d` with `approval_status=pending` and the alias `candidate`. A
version is used only once a person approves it:

```bash
docker compose --profile core --profile ml --profile ml-jobs run --rm ml-approve --version 4 \
  --approver "Name, role" --reason "Reviewed the model card; meets the agreed thresholds"
```

`approve.py` copies the version into `readmission_30d_production`, makes the copy `champion`, records who approved
it, when and why on both versions, and retires the previous champion. It refuses versions that are not pending, and
versions trained on synthetic data (`--allow-synthetic` overrides that, for demonstrations only).

MLflow has sign-in (basic auth; passwords in `.env`), and the separation is enforced by it, not by procedure:

| MLflow user | Used by | Can |
|---|---|---|
| `trainer` | the training job (`ml-train`) | edit experiment `readmission-30d` and model `readmission_30d` |
| `approver` | the person approving (`ml-approve`) | change `readmission_30d_production`; tag `readmission_30d` versions |
| `scientist` | notebooks | read everything; create and run their own experiments |
| `admin` | administration | everything |

MLflow's permissions are per model, and editing a model covers both new versions and aliases, so the trainer's model
and the approved model are separate. Checked: the trainer cannot set `champion`, add a version to, or edit
`readmission_30d_production`; anonymous requests are refused. Before production: MLflow behind Keycloak instead of
its own passwords, and one MLflow login per person.

## Known limits (pilot)

- The demo data is synthetic and readmissions in it are close to random: the model's accuracy is at chance level,
  as expected. The pipeline, not the model, is what is being tested.
- JupyterHub signs in through Keycloak with `HDW_JUPYTERHUB_AUTH_MODE=oidc` (tested 17 Nov 2026: role
  `data_scientist` in, `data_engineer` in as admin, others refused). The default stays the one local `scientist`
  account. `keycloak-sync` adds the `jupyterhub` client to a realm created before it existed.
- Notebooks share one MLflow login, `scientist`.
- All notebook users share the `hdw_ml` database login; queries carry the user's name (`application_name`), but
  production should issue per-user credentials (OpenBao dynamic secrets).
- Notebook servers are processes in one container. Container memory is capped at 1.5 GB, and servers idle for an
  hour are stopped.
