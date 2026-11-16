-- 003 Clinical: inpatient and outpatient schemas.
SET ROLE hdw_owner;

CREATE TABLE clinical_inpatient.admission (
  encounter_id          text PRIMARY KEY REFERENCES core.encounter ON DELETE CASCADE,
  patient_id            text NOT NULL REFERENCES core.patient,
  facility_id           text NOT NULL REFERENCES core.facility,
  attending_provider_id text REFERENCES core.provider,
  ward                  text,
  admission_type        text CHECK (admission_type IN ('emergency', 'elective', 'maternity', 'transfer')),
  admitted_at           timestamptz NOT NULL,
  discharged_at         timestamptz,
  discharge_disposition text,
  status                text NOT NULL CHECK (status IN ('in-progress', 'finished', 'cancelled')),
  confidentiality       char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity           text[] NOT NULL DEFAULT '{}',
  note                  text,
  source_recorded_at    timestamptz,
  loaded_at             timestamptz NOT NULL DEFAULT now(),
  CHECK (discharged_at IS NULL OR discharged_at >= admitted_at)
);
CREATE INDEX ON clinical_inpatient.admission (patient_id);
CREATE INDEX ON clinical_inpatient.admission (facility_id, admitted_at);

CREATE TABLE clinical_inpatient.diagnosis (
  diagnosis_id text PRIMARY KEY,
  encounter_id text NOT NULL REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  icd10_code   text NOT NULL,
  rank         smallint NOT NULL DEFAULT 1,
  recorded_at  timestamptz,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON clinical_inpatient.diagnosis (encounter_id);

-- High-volume vitals: partitioned by month so old months can be detached and archived cheaply.
CREATE TABLE clinical_inpatient.observation (
  observation_id text NOT NULL,
  encounter_id   text NOT NULL REFERENCES clinical_inpatient.admission ON DELETE CASCADE,
  loinc_code     text NOT NULL,
  value_num      numeric(10, 2),
  unit           text,
  observed_at    timestamptz NOT NULL,
  loaded_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (observation_id, observed_at)
) PARTITION BY RANGE (observed_at);
CREATE INDEX ON clinical_inpatient.observation (encounter_id);

DO $$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series('2023-01-01'::date, '2027-12-01'::date, interval '1 month')::date LOOP
    EXECUTE format(
      'CREATE TABLE clinical_inpatient.%I PARTITION OF clinical_inpatient.observation FOR VALUES FROM (%L) TO (%L)',
      'observation_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month')::date);
  END LOOP;
END $$;
CREATE TABLE clinical_inpatient.observation_default PARTITION OF clinical_inpatient.observation DEFAULT;

CREATE TABLE clinical_outpatient.visit (
  encounter_id       text PRIMARY KEY REFERENCES core.encounter ON DELETE CASCADE,
  patient_id         text NOT NULL REFERENCES core.patient,
  facility_id        text NOT NULL REFERENCES core.facility,
  provider_id        text REFERENCES core.provider,
  department         text,
  scheduled_at       timestamptz NOT NULL,
  arrived_at         timestamptz,
  status             text NOT NULL CHECK (status IN ('planned', 'arrived', 'finished', 'cancelled', 'no-show')),
  confidentiality    char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity        text[] NOT NULL DEFAULT '{}',
  note               text,
  source_recorded_at timestamptz,
  loaded_at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON clinical_outpatient.visit (patient_id);
CREATE INDEX ON clinical_outpatient.visit (facility_id, scheduled_at);

CREATE TABLE clinical_outpatient.diagnosis (
  diagnosis_id text PRIMARY KEY,
  encounter_id text NOT NULL REFERENCES clinical_outpatient.visit ON DELETE CASCADE,
  icd10_code   text NOT NULL,
  rank         smallint NOT NULL DEFAULT 1,
  recorded_at  timestamptz,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON clinical_outpatient.diagnosis (encounter_id);
