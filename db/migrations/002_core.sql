-- 002 Core: conformed dimensions shared by every domain.
SET ROLE hdw_owner;

CREATE TABLE core.date_dim (
  date_key     integer PRIMARY KEY,           -- YYYYMMDD
  calendar_date date NOT NULL UNIQUE,
  year         smallint NOT NULL,
  quarter      smallint NOT NULL,
  month        smallint NOT NULL,
  month_start  date NOT NULL,
  day_of_week  smallint NOT NULL,             -- ISO: 1 = Monday
  is_weekend   boolean NOT NULL
);
INSERT INTO core.date_dim
SELECT to_char(d, 'YYYYMMDD')::int, d, extract(year FROM d), extract(quarter FROM d), extract(month FROM d),
       date_trunc('month', d)::date, extract(isodow FROM d), extract(isodow FROM d) IN (6, 7)
FROM (SELECT g::date AS d FROM generate_series('2015-01-01'::date, '2035-12-31'::date, interval '1 day') g) s;

CREATE TABLE core.facility (
  facility_id   text PRIMARY KEY,
  name          text NOT NULL,
  facility_type text,
  region        text,
  beds          integer CHECK (beds >= 0),
  loaded_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.organization (
  org_id    text PRIMARY KEY,
  name      text NOT NULL,
  org_type  text NOT NULL CHECK (org_type IN ('payer', 'hie', 'corporate', 'government', 'other')),
  loaded_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.vendor (
  vendor_id text PRIMARY KEY,
  name      text NOT NULL,
  country   text,
  loaded_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.product (
  product_id text PRIMARY KEY,
  name       text NOT NULL,
  category   text NOT NULL CHECK (category IN ('drug', 'supply', 'service', 'package')),
  atc_code   text,
  unit       text,
  list_price numeric(12, 2) CHECK (list_price >= 0),
  loaded_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE core.code_set (
  system  text NOT NULL,                       -- 'ICD-10', 'LOINC'
  code    text NOT NULL,
  display text NOT NULL,
  PRIMARY KEY (system, code)
);

CREATE TABLE core.provider (
  provider_id text PRIMARY KEY,
  name        text NOT NULL,
  specialty   text,
  facility_id text REFERENCES core.facility,
  loaded_at   timestamptz NOT NULL DEFAULT now()
);

-- Enterprise patient index: one row per person, whatever system they came from.
CREATE TABLE core.patient (
  patient_id        text PRIMARY KEY,          -- enterprise ID
  research_id       text NOT NULL UNIQUE,      -- keyed hash, used in de-identified outputs
  given_name        text,
  family_name       text,
  national_id       text,
  birth_date        date,
  sex               text CHECK (sex IN ('male', 'female', 'other', 'unknown')),
  phone             text,
  email             text,
  address_line      text,
  city              text,
  home_facility_id  text REFERENCES core.facility,
  confidentiality   char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity       text[] NOT NULL DEFAULT '{}',
  source_updated_at timestamptz,
  loaded_at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON core.patient (home_facility_id);

CREATE TABLE core.patient_identifier (
  source_system     text NOT NULL,
  source_patient_id text NOT NULL,
  patient_id        text NOT NULL REFERENCES core.patient ON DELETE CASCADE,
  PRIMARY KEY (source_system, source_patient_id)
);
CREATE INDEX ON core.patient_identifier (patient_id);

-- Conformed encounter: lets claims and finance reference inpatient and outpatient encounters with one foreign key.
CREATE TABLE core.encounter (
  encounter_id    text PRIMARY KEY,
  encounter_class text NOT NULL CHECK (encounter_class IN ('IMP', 'AMB')),
  patient_id      text NOT NULL REFERENCES core.patient,
  facility_id     text NOT NULL REFERENCES core.facility,
  started_at      timestamptz NOT NULL,
  confidentiality char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity     text[] NOT NULL DEFAULT '{}',
  loaded_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON core.encounter (patient_id);
CREATE INDEX ON core.encounter (facility_id, started_at);
