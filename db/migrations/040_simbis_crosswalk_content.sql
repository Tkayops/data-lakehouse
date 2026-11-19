-- 040 SIMBIS crosswalk content: payers and lab-test LOINC.
--
-- SIMBIS's reference catalogs (lab_tests, master_insurancecompany, master_tpacompany) are empty in the dump — test
-- and payer names live inline in the transactional tables. So these are curated starter sets from the common Kenyan
-- payers and lab tests, matched by name. They need billing/lab sign-off, and scripts/simbis-crosswalk-gaps.sh lists
-- the names a real load uses that are still unmapped. Additive; only inserts crosswalk rows and adds a lookup.

SET ROLE hdw_owner;

-- Payer crosswalk: the common insurers/TPAs/funds -> a stable organisation. governance.simbis_payer() already falls
-- back to a slug (and detects SHA/NHIF) for anything unmapped, so this only fixes the canonical codes and types.
INSERT INTO governance.simbis_payer_map (simbis_name, org_id, org_name, org_type) VALUES
  ('SHA',                       'ORG-SHA',      'Social Health Authority',      'government'),
  ('Social Health Authority',   'ORG-SHA',      'Social Health Authority',      'government'),
  ('NHIF',                      'ORG-SHA',      'Social Health Authority',      'government'),
  ('NHIF Social Health',        'ORG-SHA',      'Social Health Authority',      'government'),
  ('Jubilee',                   'ORG-JUBILEE',  'Jubilee Health Insurance',     'insurer'),
  ('Jubilee Insurance',         'ORG-JUBILEE',  'Jubilee Health Insurance',     'insurer'),
  ('Jubilee Health',            'ORG-JUBILEE',  'Jubilee Health Insurance',     'insurer'),
  ('AAR',                       'ORG-AAR',      'AAR Insurance',                'insurer'),
  ('AAR Insurance',             'ORG-AAR',      'AAR Insurance',                'insurer'),
  ('Britam',                    'ORG-BRITAM',   'Britam',                       'insurer'),
  ('CIC',                       'ORG-CIC',      'CIC Insurance',                'insurer'),
  ('CIC Insurance',             'ORG-CIC',      'CIC Insurance',                'insurer'),
  ('APA',                       'ORG-APA',      'APA Insurance',                'insurer'),
  ('APA Insurance',             'ORG-APA',      'APA Insurance',                'insurer'),
  ('Madison',                   'ORG-MADISON',  'Madison Insurance',            'insurer'),
  ('UAP',                       'ORG-UAP',      'UAP Old Mutual',               'insurer'),
  ('Old Mutual',                'ORG-UAP',      'UAP Old Mutual',               'insurer'),
  ('UAP Old Mutual',            'ORG-UAP',      'UAP Old Mutual',               'insurer'),
  ('Heritage',                  'ORG-LIBERTY',  'Liberty / Heritage',           'insurer'),
  ('Liberty',                   'ORG-LIBERTY',  'Liberty / Heritage',           'insurer'),
  ('First Assurance',           'ORG-FIRSTASSURANCE', 'First Assurance',        'insurer'),
  ('GA Insurance',              'ORG-GA',       'GA Insurance',                 'insurer'),
  ('ICEA',                      'ORG-ICEALION', 'ICEA Lion',                    'insurer'),
  ('ICEA Lion',                 'ORG-ICEALION', 'ICEA Lion',                    'insurer'),
  ('Sanlam',                    'ORG-SANLAM',   'Sanlam',                       'insurer'),
  ('Pacis',                     'ORG-PACIS',    'Pacis Insurance',              'insurer'),
  ('Pioneer',                   'ORG-PIONEER',  'Pioneer Assurance',            'insurer'),
  ('Kenbright',                 'ORG-KENBRIGHT','Kenbright',                    'tpa'),
  ('Minet',                     'ORG-MINET',    'Minet Kenya',                  'tpa'),
  ('MedNet',                    'ORG-MEDNET',   'MedNet',                       'tpa'),
  ('Sedgwick',                  'ORG-SEDGWICK', 'Sedgwick',                     'tpa'),
  ('Bupa',                      'ORG-BUPA',     'Bupa Global',                  'insurer'),
  ('Cigna',                     'ORG-CIGNA',    'Cigna',                        'insurer')
ON CONFLICT (simbis_name) DO NOTHING;

-- LOINC crosswalk (name-based: SIMBIS has no coded catalogue). Many aliases point at one LOINC. item_code holds the
-- normalised (upper-cased) test name; governance.loinc_for() matches a test name to a LOINC.
INSERT INTO governance.lab_loinc_map (source, item_code, loinc, long_name) VALUES
  ('simbis', 'HAEMOGLOBIN', '718-7',   'Hemoglobin [Mass/volume] in Blood'),
  ('simbis', 'HEMOGLOBIN',  '718-7',   'Hemoglobin [Mass/volume] in Blood'),
  ('simbis', 'HB',          '718-7',   'Hemoglobin [Mass/volume] in Blood'),
  ('simbis', 'HGB',         '718-7',   'Hemoglobin [Mass/volume] in Blood'),
  ('simbis', 'FULL BLOOD COUNT', '58410-2', 'CBC panel - Blood by Automated count'),
  ('simbis', 'FBC',         '58410-2', 'CBC panel - Blood by Automated count'),
  ('simbis', 'CBC',         '58410-2', 'CBC panel - Blood by Automated count'),
  ('simbis', 'WHITE BLOOD CELL COUNT', '6690-2', 'Leukocytes [#/volume] in Blood'),
  ('simbis', 'WBC',         '6690-2',  'Leukocytes [#/volume] in Blood'),
  ('simbis', 'PLATELET COUNT', '777-3', 'Platelets [#/volume] in Blood'),
  ('simbis', 'MALARIA',     '32700-7', 'Malaria smear'),
  ('simbis', 'MALARIA PARASITE', '32700-7', 'Malaria smear'),
  ('simbis', 'MPS',         '32700-7', 'Malaria smear'),
  ('simbis', 'BLOOD GLUCOSE', '2345-7', 'Glucose [Mass/volume] in Serum or Plasma'),
  ('simbis', 'RBS',         '2345-7',  'Glucose [Mass/volume] in Serum or Plasma'),
  ('simbis', 'RANDOM BLOOD SUGAR', '2345-7', 'Glucose [Mass/volume] in Serum or Plasma'),
  ('simbis', 'FBS',         '1558-6',  'Fasting glucose [Mass/volume] in Serum or Plasma'),
  ('simbis', 'FASTING BLOOD SUGAR', '1558-6', 'Fasting glucose [Mass/volume] in Serum or Plasma'),
  ('simbis', 'HBA1C',       '4548-4',  'Hemoglobin A1c/Hemoglobin.total in Blood'),
  ('simbis', 'CREATININE',  '2160-0',  'Creatinine [Mass/volume] in Serum or Plasma'),
  ('simbis', 'UREA',        '3094-0',  'Urea nitrogen [Mass/volume] in Serum or Plasma'),
  ('simbis', 'BUN',         '3094-0',  'Urea nitrogen [Mass/volume] in Serum or Plasma'),
  ('simbis', 'SODIUM',      '2951-2',  'Sodium [Moles/volume] in Serum or Plasma'),
  ('simbis', 'POTASSIUM',   '2823-3',  'Potassium [Moles/volume] in Serum or Plasma'),
  ('simbis', 'ALT',         '1742-6',  'Alanine aminotransferase [Enzymatic activity/volume]'),
  ('simbis', 'SGPT',        '1742-6',  'Alanine aminotransferase [Enzymatic activity/volume]'),
  ('simbis', 'AST',         '1920-8',  'Aspartate aminotransferase [Enzymatic activity/volume]'),
  ('simbis', 'SGOT',        '1920-8',  'Aspartate aminotransferase [Enzymatic activity/volume]'),
  ('simbis', 'TOTAL BILIRUBIN', '1975-2', 'Bilirubin.total [Mass/volume] in Serum or Plasma'),
  ('simbis', 'ALKALINE PHOSPHATASE', '6768-6', 'Alkaline phosphatase [Enzymatic activity/volume]'),
  ('simbis', 'ALP',         '6768-6',  'Alkaline phosphatase [Enzymatic activity/volume]'),
  ('simbis', 'ALBUMIN',     '1751-7',  'Albumin [Mass/volume] in Serum or Plasma'),
  ('simbis', 'TOTAL PROTEIN', '2885-2', 'Protein [Mass/volume] in Serum or Plasma'),
  ('simbis', 'TOTAL CHOLESTEROL', '2093-3', 'Cholesterol [Mass/volume] in Serum or Plasma'),
  ('simbis', 'HDL',         '2085-9',  'Cholesterol in HDL [Mass/volume]'),
  ('simbis', 'LDL',         '2089-1',  'Cholesterol in LDL [Mass/volume]'),
  ('simbis', 'TRIGLYCERIDES', '2571-8', 'Triglyceride [Mass/volume] in Serum or Plasma'),
  ('simbis', 'URIC ACID',   '3084-1',  'Urate [Mass/volume] in Serum or Plasma'),
  ('simbis', 'CALCIUM',     '17861-6', 'Calcium [Mass/volume] in Serum or Plasma'),
  ('simbis', 'HIV',         '7917-8',  'HIV 1+2 Ab [Presence] in Serum'),
  ('simbis', 'HIV TEST',    '7917-8',  'HIV 1+2 Ab [Presence] in Serum'),
  ('simbis', 'HIV VIRAL LOAD', '20447-9', 'HIV 1 RNA [#/volume] (viral load)'),
  ('simbis', 'CD4',         '24467-3', 'CD4 cells [#/volume] in Blood'),
  ('simbis', 'CD4 COUNT',   '24467-3', 'CD4 cells [#/volume] in Blood'),
  ('simbis', 'HBSAG',       '5196-1',  'Hepatitis B virus surface Ag [Presence] in Serum'),
  ('simbis', 'HEPATITIS B',  '5196-1', 'Hepatitis B virus surface Ag [Presence] in Serum'),
  ('simbis', 'HEPATITIS C',  '16128-1','Hepatitis C virus Ab [Presence] in Serum'),
  ('simbis', 'URINALYSIS',  '24357-6', 'Urinalysis complete panel in Urine'),
  ('simbis', 'URINE PREGNANCY TEST', '2112-1', 'Choriogonadotropin [Presence] in Urine'),
  ('simbis', 'PREGNANCY TEST', '2112-1', 'Choriogonadotropin [Presence] in Urine'),
  ('simbis', 'HCG',         '2106-3',  'Choriogonadotropin [Units/volume] in Serum or Plasma'),
  ('simbis', 'ESR',         '30341-2', 'Erythrocyte sedimentation rate'),
  ('simbis', 'CRP',         '1988-5',  'C reactive protein [Mass/volume] in Serum or Plasma'),
  ('simbis', 'TSH',         '3016-3',  'Thyrotropin [Units/volume] in Serum or Plasma'),
  ('simbis', 'STOOL MICROSCOPY', '10700-7', 'Ova and parasites identified in Stool'),
  ('simbis', 'BLOOD GROUP', '883-9',   'ABO group [Type] in Blood'),
  ('simbis', 'INR',         '6301-6',  'INR in Platelet poor plasma by Coagulation assay'),
  ('simbis', 'PROTHROMBIN TIME', '5902-2', 'Prothrombin time (PT)'),
  ('simbis', 'PT',          '5902-2',  'Prothrombin time (PT)'),
  ('simbis', 'APTT',        '14979-9', 'aPTT in Platelet poor plasma')
ON CONFLICT (source, item_code) DO NOTHING;

-- Match a SIMBIS test name to a LOINC: exact on the normalised name, else the longest mapped name it contains.
CREATE OR REPLACE FUNCTION governance.loinc_for(test_name text) RETURNS text
  LANGUAGE sql STABLE PARALLEL SAFE
  AS $$
    SELECT loinc FROM governance.lab_loinc_map
     WHERE source = 'simbis' AND active
       AND (upper(trim(test_name)) = item_code OR upper(trim(test_name)) LIKE '%' || item_code || '%')
     ORDER BY (upper(trim(test_name)) = item_code) DESC, length(item_code) DESC
     LIMIT 1
  $$;
GRANT EXECUTE ON FUNCTION governance.loinc_for(text) TO PUBLIC;
RESET ROLE;
