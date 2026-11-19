-- 039 SIMBIS slice 10: the fixed-asset register. Additive. DRAFT.

SET ROLE hdw_owner;

CREATE TABLE IF NOT EXISTS staging.simbis_assets_register (
  asset_key text PRIMARY KEY, facility_location text, asset_class text, name text, device_type text,
  manufacturer text, model text, serial_number text, acquired_on date, purchase_cost numeric(13,2), status text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());
GRANT SELECT, INSERT, UPDATE ON staging.simbis_assets_register TO hdw_loader;

CREATE OR REPLACE VIEW staging.simbis_assets AS
SELECT 'SMB-' || asset_key AS asset_id,
       case when nullif(trim(facility_location),'') is not null then 'SMB-'||facility_location end AS facility_id,
       nullif(trim(asset_class),'') AS asset_class, nullif(trim(name),'') AS name, nullif(trim(device_type),'') AS device_type,
       nullif(trim(manufacturer),'') AS manufacturer, nullif(trim(model),'') AS model, nullif(trim(serial_number),'') AS serial_number,
       null::text AS location, acquired_on, purchase_cost, nullif(trim(status),'') AS status,
       null::text AS risk_class, null::integer AS service_interval_months, null::date AS next_service_due
FROM staging.simbis_assets_register;
GRANT SELECT ON staging.simbis_assets TO hdw_loader, hdw_owner;
RESET ROLE;

-- Deferred: depreciation schedule, maintenance work orders, disposals/transfers; procurement (suppliers, POs).
