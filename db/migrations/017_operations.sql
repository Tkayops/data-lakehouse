-- 017 Whiteboard stage 4: supporting operations. Assets and medical devices, maintenance, wards and beds, staffing,
-- utilities. No patient data here, so no row-level security; the policy's operations domain decides who may read it.
SET ROLE hdw_owner;

CREATE SCHEMA IF NOT EXISTS operations AUTHORIZATION hdw_owner;

-- FHIR Location (ward) with its bed count.
CREATE TABLE operations.ward (
  facility_id text NOT NULL REFERENCES core.facility,
  ward        text NOT NULL,
  ward_type   text NOT NULL CHECK (ward_type IN ('critical_care', 'maternity', 'medical', 'paediatric', 'surgical')),
  beds        integer NOT NULL CHECK (beds >= 0),
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (facility_id, ward)
);

-- The asset register; medical devices are FHIR Device.
CREATE TABLE operations.asset (
  asset_id                text PRIMARY KEY,
  facility_id             text NOT NULL REFERENCES core.facility,
  asset_class             text NOT NULL CHECK (asset_class IN ('medical_device', 'building_plant', 'vehicle', 'it')),
  name                    text NOT NULL,
  device_type             text NOT NULL,
  manufacturer            text,
  model                   text,
  serial_number           text,
  location                text,
  acquired_on             date NOT NULL,
  purchase_cost           numeric(12, 2) NOT NULL CHECK (purchase_cost >= 0),
  status                  text NOT NULL CHECK (status IN ('in_service', 'under_repair', 'retired')),
  risk_class              text CHECK (risk_class IN ('I', 'IIa', 'IIb', 'III', 'IVD')),
  service_interval_months integer NOT NULL CHECK (service_interval_months > 0),
  next_service_due        date,
  loaded_at               timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON operations.asset (facility_id, asset_class);

CREATE TABLE operations.maintenance_work_order (
  work_order_id  text PRIMARY KEY,
  asset_id       text NOT NULL REFERENCES operations.asset ON DELETE CASCADE,
  kind           text NOT NULL CHECK (kind IN ('preventive', 'corrective')),
  opened_at      timestamptz NOT NULL,
  closed_at      timestamptz,
  status         text NOT NULL CHECK (status IN ('open', 'closed')),
  cost           numeric(12, 2) NOT NULL CHECK (cost >= 0),
  downtime_hours numeric(8, 1) NOT NULL CHECK (downtime_hours >= 0),
  loaded_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON operations.maintenance_work_order (asset_id, opened_at);

-- Resource management: shifts planned and worked per ward, month and role.
CREATE TABLE operations.ward_staffing (
  facility_id    text NOT NULL,
  ward           text NOT NULL,
  month          date NOT NULL,
  staff_role     text NOT NULL CHECK (staff_role IN ('nurse', 'doctor', 'support')),
  planned_shifts integer NOT NULL CHECK (planned_shifts >= 0),
  worked_shifts  integer NOT NULL CHECK (worked_shifts >= 0),
  loaded_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (facility_id, ward, month, staff_role),
  FOREIGN KEY (facility_id, ward) REFERENCES operations.ward
);

CREATE TABLE operations.utility_reading (
  facility_id text NOT NULL REFERENCES core.facility,
  utility     text NOT NULL CHECK (utility IN ('electricity', 'water', 'medical_oxygen', 'diesel')),
  month       date NOT NULL,
  quantity    numeric(14, 2) NOT NULL CHECK (quantity >= 0),
  unit        text NOT NULL,
  cost        numeric(14, 2) NOT NULL CHECK (cost >= 0),
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (facility_id, utility, month)
);

GRANT USAGE ON SCHEMA operations TO hdw_api;
ALTER DEFAULT PRIVILEGES FOR ROLE hdw_owner IN SCHEMA operations GRANT SELECT ON TABLES TO hdw_api;
GRANT SELECT ON ALL TABLES IN SCHEMA operations TO hdw_api;

SELECT governance.refresh_catalog();
