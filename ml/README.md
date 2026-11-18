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
| `mlflow/bootstrap_users.py` | MLflow users and permissions (service `mlflow-init`): `trainer`, `approver`, `api`, `monitor`; each data scientist's own user (`--person`). |
| `jupyterhub/people.py` | Each data scientist's own warehouse and MLflow logins, kept in the hub's state volume (root only). |
| `notebooks/` | Example notebooks, copied into each user's home on first start. |
| `tests/e2e_workbench.py` | Signs in, runs the example notebook in a real kernel, and checks access and network isolation. |

## Run it

```bash
COMPOSE_PROFILES=core,pipeline,ml docker compose up -d        # MLflow on :5000, JupyterHub on :8888
docker compose --profile core --profile tools run --rm dbt build --selector ml       # rebuild the ML zone now
COMPOSE_PROFILES=core,ml,ml-jobs docker compose run --rm ml-train                    # train and register
scripts/add-ml-user.sh scientist                                                    # a person's own logins (once per person)
docker compose exec -T jupyterhub python3 - < ml/tests/e2e_workbench.py              # end-to-end check
```

Airflow rebuilds the ML zone after every successful 15-minute warehouse build (task `ml_features`). It never
blocks a publish. Dev sign-in to JupyterHub: user `scientist`, password `JUPYTERHUB_DEV_PASSWORD` in `.env`.

**One login per person.** Every data scientist needs their own logins before their first notebook server starts:
`scripts/add-ml-user.sh NAME` (NAME as they sign in to JupyterHub) creates a warehouse login `ml_<name>` (a member
of `hdw_ml`: schemas ml and mart, read-only, every read audited by pgAudit) and an MLflow user `NAME` that manages
its own experiment `notebooks/NAME`; JupyterHub gives both to that person's notebook server only. No password is
printed or stored in the repository. `scripts/remove-ml-user.sh NAME` offboards a person; `--list` shows who has
logins, for the access review. The training and drift jobs keep their service logins.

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
| one per person | that person's notebooks (`scripts/add-ml-user.sh`) | read everything; manage their own experiment `notebooks/<name>`; create and run others |
| `api` | the Data API | read the approved model to score stays |
| `monitor` | the drift job (`ml-drift`) | read models; write experiment `readmission-30d-monitoring` |
| `admin` | administration | everything |

MLflow's permissions are per model, and editing a model covers both new versions and aliases, so the trainer's model
and the approved model are separate. Checked: the trainer cannot set `champion`, add a version to, or edit
`readmission_30d_production`; anonymous requests are refused. Before production: MLflow behind Keycloak instead of
its own passwords, and one MLflow login per person.

## Readmission risk for care (week 3)

The Data API scores a finished stay with the approved model: `POST /fhir/Encounter/{id}/$readmission-risk` returns a
FHIR RiskAssessment (probability, high or low against the follow-up threshold, model version) and stores it in
`serving.risk_assessment` with the exact features used. It is a read of that patient's record for policy (consent,
labels, facility) and is allowed only for care (purpose TREAT or ETREAT). The API signs in to MLflow as `api`
(read only) and uses the `champion` of `readmission_30d_production`; with none approved it refuses (503). For
testing on a laptop, `HDW_PREDICTION_ALLOW_CANDIDATE=true` lets it use the newest `candidate`, and each result then
says it is not for care decisions.

The features come from `serving.readmission_features_live`, the same SQL as `ml.readmission_features`
(`pipeline/dbt/macros/readmission.sql`) run under the caller's row-level security. On the 908 training stays both
give identical features. Stays the ML zone leaves out (research refused, restricted) can be scored for care.

## Drift and accuracy monitoring (week 3)

```bash
docker compose --profile core --profile ml --profile ml-jobs run --rm ml-drift
```

`monitoring/drift.py` takes the approved model (or, until one exists, the newest candidate) and compares the last 6
months of discharges with the stays it was trained on: Evidently checks every feature and the score for drift, and
accuracy is compared with the model's test stays, overall and by age band, sex and facility (groups under 5 hidden;
AUROC and sensitivity only with 10 readmissions and 10 non-readmissions). It logs to the MLflow experiment
`readmission-30d-monitoring` as `monitor`: both Evidently reports (HTML), `accuracy_by_group.csv`, `summary.json`,
and the tag `alert=true` when 30% or more of the columns drift or AUROC falls 0.10 below the model's test AUROC. It
runs in its own image (`monitoring/Dockerfile`) because Evidently 0.7.23 does not support pandas 3. Airflow runs it
every Monday at 03:00 (`hdw_ml_drift_weekly`, from a separate environment in the Airflow image), and a run that raises
an alert fails so it shows in Airflow.

## Known limits (pilot)

- The demo data is synthetic and readmissions in it are close to random: the model's accuracy is at chance level,
  as expected. The pipeline, not the model, is what is being tested.
- JupyterHub signs in through Keycloak with `HDW_JUPYTERHUB_AUTH_MODE=oidc` (tested 17 Nov 2026: role
  `data_scientist` in, `data_engineer` in as admin, others refused). The default stays the one local `scientist`
  account. `keycloak-sync` adds the `jupyterhub` client to a realm created before it existed.
- With OpenBao (profile `vault`, `scripts/bao.sh init`), each person's warehouse login is issued by OpenBao when their
  notebook server starts, for 8 hours, named `v-<person>-…`, and dropped when it expires (restart the server for a new
  one). Without it, and for MLflow always, the passwords from `scripts/add-ml-user.sh` last until it is run again;
  production should put MLflow behind Keycloak.
- Notebook servers are processes in one container. Container memory is capped at 1.5 GB, and servers idle for an
  hour are stopped.
