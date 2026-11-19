-- 034 SIMBIS foundation masters + crosswalk skeletons.
--
-- The reference dimensions every clinical/financial slice joins: facilities, providers, organizations (payers) and
-- products (items/services/drugs). SIMBIS dimension keys are namespaced 'SMB-<code>' so they never collide with the
-- demo's (F001, ORG-GOV, …). This migration also aligns slices 1–2's facility/provider/payer references to the same
-- namespace and crosswalk, and lays down empty crosswalk tables (payer seeded; LOINC and drug skeletons) that the
-- labs and pharmacy slices fill.
--
-- Additive: new staging tables/views, crosswalk tables, UNION branches in dbt, and CREATE OR REPLACE of two views
-- from slices 1–2. DRAFT: crosswalk contents need clinical/billing sign-off. Nothing loads data.

SET ROLE hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- Crosswalks.
-- Payer: a SIMBIS insurer/TPA name -> a canonical organisation. Overrides live here; anything unmapped falls back to
-- a slug, with SHA/NHIF detected by name. core.organization and the cover identifiers (slice 1) both use it.
CREATE TABLE IF NOT EXISTS governance.simbis_payer_map (
  simbis_name text PRIMARY KEY,
  org_id   text NOT NULL,
  org_name text NOT NULL,
  org_type text NOT NULL DEFAULT 'insurer' CHECK (org_type IN ('insurer', 'tpa', 'employer', 'government')),
  active   boolean NOT NULL DEFAULT true
);
GRANT SELECT ON governance.simbis_payer_map TO PUBLIC;

-- The organisation for a SIMBIS payer name: the override if present, else a slug; SHA/NHIF -> the government fund.
CREATE OR REPLACE FUNCTION governance.simbis_payer(name text)
  RETURNS TABLE (org_id text, org_name text, org_type text, is_sha boolean)
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT m.org_id, m.org_name, m.org_type, m.org_type = 'government'
      FROM governance.simbis_payer_map m WHERE m.active AND upper(m.simbis_name) = upper(trim(name))
    UNION ALL
    SELECT CASE WHEN name ~* '(SHA|NHIF|social health)' THEN 'SMB-SHA'
                ELSE 'SMB-' || upper(regexp_replace(trim(name), '[^A-Za-z0-9]+', '', 'g')) END,
           trim(name),
           CASE WHEN name ~* '(SHA|NHIF|social health)' THEN 'government' ELSE 'insurer' END,
           name ~* '(SHA|NHIF|social health)'
     WHERE nullif(trim(name), '') IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM governance.simbis_payer_map m WHERE m.active AND upper(m.simbis_name) = upper(trim(name)))
    LIMIT 1
  $$;
GRANT EXECUTE ON FUNCTION governance.simbis_payer(text) TO PUBLIC;

-- Lab and drug code crosswalks: skeletons the labs (slice 5) and pharmacy (slice 7) slices fill. A local item code in
-- a source maps to a standard concept; results/drugs join these to publish coded data and OMOP measurement/exposure.
CREATE TABLE IF NOT EXISTS governance.lab_loinc_map (
  source text NOT NULL, item_code text NOT NULL, loinc text, long_name text, active boolean NOT NULL DEFAULT true,
  PRIMARY KEY (source, item_code));
CREATE TABLE IF NOT EXISTS governance.drug_rxnorm_map (
  source text NOT NULL, item_code text NOT NULL, rxnorm text, atc text, ingredient text, active boolean NOT NULL DEFAULT true,
  PRIMARY KEY (source, item_code));
GRANT SELECT ON governance.lab_loinc_map, governance.drug_rxnorm_map TO PUBLIC;

-- ---------------------------------------------------------------------------------------------------------------
-- Landing tables (written by the loader). Single-column keys for the loader's upsert; composite keys are built in the
-- loader as 'kind:value'.
CREATE TABLE IF NOT EXISTS staging.simbis_master_location (
  locationcode text PRIMARY KEY, locationname text, operational_beds integer, status text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_master_doctor (
  doctorcode text PRIMARY KEY, doctorname text, specialty text, department text, locationcode text, status text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_payer (
  payer_key text PRIMARY KEY,   -- kind || ':' || name
  kind text NOT NULL, name text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE IF NOT EXISTS staging.simbis_product (
  product_key text PRIMARY KEY,  -- product_type || ':' || itemcode
  product_type text NOT NULL,    -- drug | service | item
  itemcode text NOT NULL, itemname text, category text, unit text, list_price numeric(13,2),
  generic_name text, manufacturer text, formula text,
  updated_at timestamptz NOT NULL DEFAULT now(), landed_at timestamptz NOT NULL DEFAULT now());

GRANT SELECT, INSERT, UPDATE ON staging.simbis_master_location, staging.simbis_master_doctor,
  staging.simbis_payer, staging.simbis_product TO hdw_loader;

-- ---------------------------------------------------------------------------------------------------------------
-- Normalised dimension views (the published columns).
CREATE OR REPLACE VIEW staging.simbis_facilities AS
SELECT 'SMB-' || locationcode AS facility_id, nullif(trim(locationname), '') AS name,
       'hospital'::text AS facility_type, null::text AS region,
       nullif(operational_beds, 0) AS beds, null::text AS ownership
FROM staging.simbis_master_location;

CREATE OR REPLACE VIEW staging.simbis_providers AS
SELECT 'SMB-' || doctorcode AS provider_id, nullif(trim(doctorname), '') AS name,
       coalesce(nullif(trim(specialty), ''), nullif(trim(department), '')) AS specialty,
       case when nullif(trim(locationcode), '') is not null then 'SMB-' || locationcode end AS facility_id
FROM staging.simbis_master_doctor;

CREATE OR REPLACE VIEW staging.simbis_organizations AS
SELECT DISTINCT ON (o.org_id) o.org_id, o.org_name AS name,
       CASE WHEN o.is_sha THEN 'government' ELSE p.kind END AS org_type   -- the known kind beats the crosswalk default
FROM staging.simbis_payer p, LATERAL governance.simbis_payer(p.name) o
WHERE o.org_id IS NOT NULL
ORDER BY o.org_id, (p.kind = 'insurer') DESC;

CREATE OR REPLACE VIEW staging.simbis_products AS
SELECT DISTINCT ON (itemcode)
       'SMB-' || itemcode AS product_id, nullif(trim(itemname), '') AS name,
       nullif(trim(category), '') AS category, null::text AS atc_code,
       nullif(trim(unit), '') AS unit, list_price
FROM staging.simbis_product
ORDER BY itemcode, (product_type = 'drug') DESC, product_type;   -- a drug wins a code clash
GRANT SELECT ON staging.simbis_facilities, staging.simbis_providers, staging.simbis_organizations,
  staging.simbis_products TO hdw_loader, hdw_owner;

-- ---------------------------------------------------------------------------------------------------------------
-- Align slices 1–2 to the SMB- namespace and the payer crosswalk.
-- Encounters: facility and provider keys now match core.facility / core.provider.
CREATE OR REPLACE VIEW staging.simbis_visits AS
SELECT visitcode,
       patientcode,
       nullif(trim(department), '')      AS department,
       case when nullif(trim(provider_code), '') is not null then 'SMB-' || provider_code end AS provider_code,
       started_at,
       registration_date,
       nullif(trim(status), '')          AS status,
       nullif(trim(note), '')            AS note,
       nullif(trim(referral_source), '') AS referral_source,
       case when nullif(trim(location_code), '') is not null then 'SMB-' || location_code end AS facility_id,
       'N'::char(1)                       AS confidentiality,
       array_to_string(governance.sensitivity_labels('department', department), ',') AS sensitivity,
       coalesce(started_at, registration_date::timestamptz, updated_at) AS source_recorded_at,
       updated_at
FROM staging.simbis_master_visitentry;

-- Cover identifiers now use the payer crosswalk: the government fund -> 'sha', otherwise 'insurer/<org id>'.
CREATE OR REPLACE VIEW staging.simbis_cover AS
SELECT s.customercode AS patient_no,
       CASE WHEN o.is_sha THEN 'sha' ELSE 'insurer/' || o.org_id END AS payer_system,
       s.member_no
FROM staging.simbis_master_customer s, LATERAL governance.simbis_payer(s.payer) o
WHERE nullif(trim(s.payer), '') IS NOT NULL AND s.member_no IS NOT NULL AND o.org_id IS NOT NULL;

GRANT SELECT ON staging.simbis_visits, staging.simbis_cover TO hdw_loader, hdw_owner;
RESET ROLE;
