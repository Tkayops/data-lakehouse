#!/bin/sh
# End-to-end check of the Afya ID matching (migration 029) with four synthetic records written at the source:
#   1. a second registration of an existing patient, same national ID  -> linked to that person's Afya ID
#   2. no national ID, same name, date of birth, sex and phone          -> linked by score
#   3. same family name and date of birth, another given name, no phone -> a new Afya ID, queued for a person
#   4. nobody like it                                                    -> a new Afya ID
# then a reviewer decides item 3 ("a different person"). Prints PASS/FAIL lines and no identifier values. The test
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
      AND value_hash IN (SELECT mpi.identifier_hash('ehr-mrn', 'MRN99000' || n) FROM generate_series(1, 4) n)" || true
  for a in $(cat /tmp/hdw-afya-orphans.$$); do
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
     SELECT 'MRN990004', 'Zawadi', 'Testperson', NULL, '1999-01-01', 'F', NULL, 'F001', 'Northtown', confidentiality, sensitivity FROM ehr.patients WHERE patient_no = 'MRN000001'"
for i in $(seq 1 60); do [ "$(wh "SELECT count(*) FROM staging.ehr_patients WHERE patient_no LIKE 'MRN99%'")" = 4 ] && break; sleep 2; done
check "4 test records reached staging" "$(wh "SELECT count(*) FROM staging.ehr_patients WHERE patient_no LIKE 'MRN99%'")" 4
docker compose --profile core --profile tools run --rm dbt build --target dev 2>&1 | grep -E 'Done\.' || true

check "1. second registration, same national ID: same Afya ID" "$(afya_of MRN990001)" "$(afya_of MRN000001)"
check "2. no national ID, same name, birth date, sex, phone: same Afya ID by score" "$(afya_of MRN990002)" "$(afya_of MRN000002)"
a3=$(afya_of MRN990003); a4=$(afya_of MRN990004)
check "3. possible sibling: a new Afya ID" "$( [ -n "$a3" ] && [ "$a3" != "$(afya_of MRN000003)" ] && echo new)" new
check "3. ... queued for a person" "$(wh "SELECT count(*) FROM mpi.review_item WHERE afya_id = '$a3' AND status = 'open'")" 1
check "4. nobody like it: a new Afya ID, not queued" "$( [ -n "$a4" ] && echo new)$(wh "SELECT count(*) FROM mpi.review_item WHERE afya_id = '$a4'")" new0
check "the two linked records did not add people" "$(wh "SELECT count(*) FROM core.patient WHERE patient_id IN ('$(afya_of MRN000001)', '$(afya_of MRN000002)')")" 2
item=$(wh "SELECT id FROM mpi.review_item WHERE afya_id = '$a3'")
wh "SELECT mpi.decide($item, NULL, 'test.reviewer')" >/dev/null
check "reviewer keeps item 3 separate" "$(wh "SELECT status FROM mpi.review_item WHERE id = $item")" kept_separate
check "every Afya ID is well formed" "$(wh "SELECT count(*) FROM core.patient WHERE NOT mpi.valid_afya_id(patient_id)")" 0
[ "$fail" = 0 ] && echo "afya-id-check: PASS (test records are being removed)" || echo "afya-id-check: FAIL"
exit "$fail"
