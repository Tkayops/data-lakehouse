#!/bin/sh
# End-to-end check of the Afya ID matching (migration 029) with four synthetic records written at the source:
#   1. a second registration of an existing patient, same national ID  -> linked to that person's Afya ID
#   2. no national ID, same name, date of birth, sex and phone          -> linked by score
#   3. same family name and date of birth, another given name, no phone -> a new Afya ID, queued for a person
#   4. nobody like it                                                    -> a new Afya ID
#   5. another near-match like 3                                         -> queued too
# then a data steward decides through the API: 3 is the same person (merged at the next build), 5 is not. Prints PASS/FAIL lines and no identifier values. The test
# records are removed from the source and the register afterwards. Needs core + pipeline running.
set -eu
cd "$(dirname "$0")/.."
src() { docker compose exec -T source-ehr psql -U postgres -d source -v ON_ERROR_STOP=1 -qAt -c "$1"; }
wh() { docker compose exec -T warehouse psql -U postgres -d hdw -v ON_ERROR_STOP=1 -qAt -c "$1"; }
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got '$2', expected '$3')"; fail=1; fi; }
afya_of() { wh "SELECT patient_id FROM core.patient_identifier WHERE source_patient_id = '$1'"; }
cleanup() {
  src "DELETE FROM ehr.patients WHERE patient_no LIKE 'MRN99%'" || true
  for i in $(seq 1 60); do [ "$(wh "SELECT count(*) FROM staging.ehr_patients WHERE patient_no LIKE 'MRN99%'")" = 0 ] && break; sleep 2; done
  docker compose --profile core --profile tools run --rm dbt build --target dev >/dev/null 2>&1 || true
  wh "SELECT afya_id FROM mpi.identifier WHERE system = 'ehr-mrn' AND active AND afya_id NOT IN (SELECT patient_id FROM core.patient)" > /tmp/hdw-afya-orphans.$$ || true
  # The test hospital numbers linked to real people: found by their hash, which needs the column key (from .env, passed
  # to psql as PGOPTIONS through the environment, never on a command line).
  PGOPTIONS="-c hdw.column_key=$(grep '^HDW_COLUMN_KEY=' .env | cut -d= -f2-)" docker compose exec -T -e PGOPTIONS warehouse \
    psql -U postgres -d hdw -qAt -c "DELETE FROM mpi.identifier WHERE system = 'ehr-mrn'
      AND value_hash IN (SELECT mpi.identifier_hash('ehr-mrn', 'MRN99000' || n) FROM generate_series(1, 5) n)" || true
  for a in $(cat /tmp/hdw-afya-orphans.$$) $(wh "SELECT afya_id FROM mpi.person WHERE status = 'merged' AND afya_id NOT IN (SELECT afya_id FROM mpi.identifier WHERE active)"); do
    wh "DELETE FROM mpi.review_item WHERE afya_id = '$a'; DELETE FROM mpi.identifier WHERE afya_id = '$a';
        UPDATE mpi.person SET merged_into = NULL WHERE merged_into = '$a'; DELETE FROM mpi.person WHERE afya_id = '$a'" || true
  done
  rm -f /tmp/hdw-afya-orphans.$$
}
trap cleanup EXIT

src "INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, home_facility, town, confidentiality, sensitivity)
     SELECT 'MRN990001', first_name, last_name, national_id, dob, gender, NULL, 'F001', 'Northtown', confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000001';
     INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, home_facility, town, confidentiality, sensitivity)
     SELECT 'MRN990002', first_name, last_name, NULL, dob, gender, phone, home_facility, town, confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000002';
     INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, home_facility, town, confidentiality, sensitivity)
     SELECT 'MRN990003', 'Grace', last_name, NULL, dob, gender, NULL, home_facility, town, confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000003';
     INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, home_facility, town, confidentiality, sensitivity)
     SELECT 'MRN990004', 'Zawadi', 'Testperson', NULL, '1999-01-01', 'F', NULL, 'F001', 'Northtown', confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000001';
     INSERT INTO ehr.patients (patient_no, first_name, last_name, national_id, dob, gender, phone, home_facility, town, confidentiality, sensitivity)
     SELECT 'MRN990005', 'Hope', last_name, NULL, dob, gender, NULL, home_facility, town, confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000003'"
for i in $(seq 1 60); do [ "$(wh "SELECT count(*) FROM staging.ehr_patients WHERE patient_no LIKE 'MRN99%'")" = 5 ] && break; sleep 2; done
check "5 test records reached staging" "$(wh "SELECT count(*) FROM staging.ehr_patients WHERE patient_no LIKE 'MRN99%'")" 5
docker compose --profile core --profile tools run --rm dbt build --target dev 2>&1 | grep -E 'Done\.' || true

check "1. second registration, same national ID: same Afya ID" "$(afya_of MRN990001)" "$(afya_of MRN000001)"
check "2. no national ID, same name, birth date, sex, phone: same Afya ID by score" "$(afya_of MRN990002)" "$(afya_of MRN000002)"
a3=$(afya_of MRN990003); a4=$(afya_of MRN990004)
check "3. possible sibling: a new Afya ID" "$( [ -n "$a3" ] && [ "$a3" != "$(afya_of MRN000003)" ] && echo new)" new
check "3. ... queued for a person" "$(wh "SELECT count(*) FROM mpi.review_item WHERE afya_id = '$a3' AND status = 'open'")" 1
check "4. nobody like it: a new Afya ID, not queued" "$( [ -n "$a4" ] && echo new)$(wh "SELECT count(*) FROM mpi.review_item WHERE afya_id = '$a4'")" new0
check "the two linked records did not add people" "$(wh "SELECT count(*) FROM core.patient WHERE patient_id IN ('$(afya_of MRN000001)', '$(afya_of MRN000002)')")" 2
item=$(wh "SELECT id FROM mpi.review_item WHERE afya_id = '$a3'")
# The steward decides through the API, as the records viewer does (a local test token: AUTH_MODE=dev).
steward=$(uv run --no-project -q --with pyjwt python scripts/dev_token.py data_steward --clearance V 2>/dev/null)
queue=$(curl -s -H "Authorization: Bearer $steward" -H "X-Purpose-Of-Use: HOPERAT" -H "X-Access-Reason: afya-id-check" \
  http://127.0.0.1:8000/api/v1/afya/review | python3 -c "import json,sys; print(','.join(str(i['id']) for i in json.load(sys.stdin)['items']))")
check "the review queue lists item 3" "$(echo ",$queue," | grep -c ",$item,")" 1
check "a steward's decision without a reason is refused" "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $steward" \
  -H "X-Purpose-Of-Use: HOPERAT" -H 'Content-Type: application/json' -d '{"decision":"different"}' http://127.0.0.1:8000/api/v1/afya/review/$item)" 400
decide() {  # item, json body
  curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $steward" -H "X-Purpose-Of-Use: HOPERAT" \
    -H "X-Access-Reason: afya-id-check" -H 'Content-Type: application/json' -d "$2" "http://127.0.0.1:8000/api/v1/afya/review/$1"
}
a03=$(afya_of MRN000003)
check "the steward links item 3 to MRN000003's person (API)" "$(decide "$item" "{\"decision\":\"same\",\"afya_id\":\"$a03\"}")" 200
item5=$(wh "SELECT id FROM mpi.review_item WHERE afya_id = '$(afya_of MRN990005)'")
check "the steward keeps the other near-match separate (API)" "$(decide "$item5" '{"decision":"different"}')" 200
docker compose --profile core --profile tools run --rm dbt build --target dev 2>&1 | grep -E 'Done\.' || true
check "after the next build, item 3's hospital number belongs to MRN000003's person" "$(afya_of MRN990003)" "$a03"
check "... its provisional Afya ID is retired and points there" "$(wh "SELECT status || ' ' || merged_into FROM mpi.person WHERE afya_id = '$a3'")" "merged $a03"
check "... and is gone from the published patients" "$(wh "SELECT count(*) FROM core.patient WHERE patient_id = '$a3'")" 0
check "... and still finds the person" "$(wh "SELECT coalesce(merged_into, afya_id) FROM mpi.person WHERE afya_id = '$a3'")" "$a03"
check "the separate one keeps its own Afya ID" "$(wh "SELECT status FROM mpi.review_item WHERE id = $item5")" kept_separate
check "every Afya ID is well formed" "$(wh "SELECT count(*) FROM core.patient WHERE NOT mpi.valid_afya_id(patient_id)")" 0
[ "$fail" = 0 ] && echo "afya-id-check: PASS (test records are being removed)" || echo "afya-id-check: FAIL"
exit "$fail"
