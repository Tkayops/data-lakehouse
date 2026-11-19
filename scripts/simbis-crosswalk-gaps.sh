#!/bin/sh
# Lists the SIMBIS payer names and lab-test names that a real load uses but the crosswalks (migration 040) do not yet
# map, so billing/lab can extend them. Read-only; run after loading SIMBIS into staging (scripts/simbis-load.sh run).
#   scripts/simbis-crosswalk-gaps.sh
set -eu
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
psql() { docker compose exec -T warehouse psql -U postgres -d hdw -v ON_ERROR_STOP=1 "$@"; }

echo "== Payer names with no canonical mapping (they fall back to a slug) =="
psql -c "
SELECT DISTINCT trim(name) AS payer_name
FROM (SELECT name FROM staging.simbis_payer
      UNION SELECT payer FROM staging.simbis_master_customer WHERE nullif(trim(payer),'') IS NOT NULL) p(name)
WHERE nullif(trim(name),'') IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM governance.simbis_payer_map m
                   WHERE m.active AND upper(m.simbis_name) = upper(trim(p.name)))
ORDER BY 1;"

echo "== Lab-test names with no LOINC =="
psql -c "
SELECT DISTINCT trim(itemname) AS test_name, count(*) AS results
FROM staging.simbis_resultentry_lab
WHERE nullif(trim(itemname),'') IS NOT NULL AND governance.loinc_for(itemname) IS NULL
GROUP BY 1 ORDER BY 2 DESC, 1;"

echo "Add rows to governance.simbis_payer_map / governance.lab_loinc_map, then re-run."
