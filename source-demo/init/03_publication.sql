-- Lets Debezium read every table in the three source systems through logical replication.
GRANT USAGE ON SCHEMA ehr, billing, erp TO debezium;
GRANT SELECT ON ALL TABLES IN SCHEMA ehr, billing, erp TO debezium;
CREATE PUBLICATION dbz_publication FOR TABLES IN SCHEMA ehr, billing, erp;
