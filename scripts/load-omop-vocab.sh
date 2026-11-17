#!/bin/sh
# Loads the OMOP standardised vocabularies from an Athena download into the warehouse schema `vocab`.
#
#   1. At https://athena.ohdsi.org (free account), choose at least ICD10, LOINC, ATC, UCUM, SNOMED and RxNorm,
#      download the bundle and unzip it into a folder.
#   2. scripts/load-omop-vocab.sh /path/to/folder
#   3. docker compose --profile core --profile tools run --rm dbt build --selector ml
#
# Each file replaces its table in one transaction, so a failed load leaves the previous vocabulary in place.
# Athena files are tab-separated with a header and no quoting; dates are YYYYMMDD, which PostgreSQL reads as dates.
set -eu
dir=${1:?usage: scripts/load-omop-vocab.sh /path/to/athena/folder}
cd "$(dirname "$0")/.."
[ -f "$dir/CONCEPT.csv" ] || { echo "no CONCEPT.csv in $dir: is this an unzipped Athena download?"; exit 1; }
for name in CONCEPT VOCABULARY DOMAIN CONCEPT_CLASS RELATIONSHIP CONCEPT_RELATIONSHIP CONCEPT_SYNONYM CONCEPT_ANCESTOR DRUG_STRENGTH; do
  file="$dir/$name.csv"
  [ -f "$file" ] || { echo "skipped $name (no $name.csv)"; continue; }
  table=$(echo "$name" | tr '[:upper:]' '[:lower:]')
  echo "loading vocab.$table"
  # quote E'\b' (a character that never appears) turns CSV quoting off, as OHDSI recommends for Athena files.
  docker compose exec -T warehouse psql -U postgres -d hdw -v ON_ERROR_STOP=1 -q \
    -c "BEGIN" -c "TRUNCATE vocab.$table" \
    -c "\\copy vocab.$table FROM pstdin WITH (FORMAT csv, DELIMITER E'\\t', QUOTE E'\\b', HEADER)" \
    -c "COMMIT" < "$file"
done
docker compose exec -T warehouse psql -U postgres -d hdw -q -c "ANALYZE vocab.concept" -c "ANALYZE vocab.concept_relationship"
docker compose exec -T warehouse psql -U postgres -d hdw -At \
  -c "SELECT 'vocabularies loaded: ' || count(*) || '; concepts: ' || (SELECT count(*) FROM vocab.concept) FROM vocab.vocabulary"
echo "now rebuild the research model: docker compose --profile core --profile tools run --rm dbt build --selector ml"
