-- 019 OMOP standardised vocabularies (phase 3). Empty until the Athena download is loaded with
-- scripts/load-omop-vocab.sh; the OMOP models map source codes through them when present (concept_id 0 otherwise).
-- Tables and columns follow the OMOP CDM 5.4 vocabulary DDL. Reference data, no patient data: readable by
-- data scientists (hdw_ml) beside the omop schema.
SET ROLE hdw_owner;

CREATE SCHEMA IF NOT EXISTS vocab AUTHORIZATION hdw_owner;

CREATE TABLE vocab.concept (
  concept_id       integer      NOT NULL PRIMARY KEY,
  concept_name     varchar(255) NOT NULL,
  domain_id        varchar(20)  NOT NULL,
  vocabulary_id    varchar(20)  NOT NULL,
  concept_class_id varchar(20)  NOT NULL,
  standard_concept varchar(1),
  concept_code     varchar(50)  NOT NULL,
  valid_start_date date         NOT NULL,
  valid_end_date   date         NOT NULL,
  invalid_reason   varchar(1)
);
CREATE INDEX concept_code_idx ON vocab.concept (vocabulary_id, concept_code);

CREATE TABLE vocab.vocabulary (
  vocabulary_id         varchar(20)  NOT NULL PRIMARY KEY,
  vocabulary_name       varchar(255) NOT NULL,
  vocabulary_reference  varchar(255),
  vocabulary_version    varchar(255),
  vocabulary_concept_id integer      NOT NULL
);

CREATE TABLE vocab.domain (
  domain_id         varchar(20)  NOT NULL PRIMARY KEY,
  domain_name       varchar(255) NOT NULL,
  domain_concept_id integer      NOT NULL
);

CREATE TABLE vocab.concept_class (
  concept_class_id         varchar(20)  NOT NULL PRIMARY KEY,
  concept_class_name       varchar(255) NOT NULL,
  concept_class_concept_id integer      NOT NULL
);

CREATE TABLE vocab.relationship (
  relationship_id         varchar(20)  NOT NULL PRIMARY KEY,
  relationship_name       varchar(255) NOT NULL,
  is_hierarchical         varchar(1)   NOT NULL,
  defines_ancestry        varchar(1)   NOT NULL,
  reverse_relationship_id varchar(20)  NOT NULL,
  relationship_concept_id integer      NOT NULL
);

CREATE TABLE vocab.concept_relationship (
  concept_id_1     integer     NOT NULL,
  concept_id_2     integer     NOT NULL,
  relationship_id  varchar(20) NOT NULL,
  valid_start_date date        NOT NULL,
  valid_end_date   date        NOT NULL,
  invalid_reason   varchar(1)
);
CREATE INDEX concept_relationship_1_idx ON vocab.concept_relationship (concept_id_1, relationship_id);

CREATE TABLE vocab.concept_synonym (
  concept_id           integer       NOT NULL,
  concept_synonym_name varchar(1000) NOT NULL,
  language_concept_id  integer       NOT NULL
);

CREATE TABLE vocab.concept_ancestor (
  ancestor_concept_id      integer NOT NULL,
  descendant_concept_id    integer NOT NULL,
  min_levels_of_separation integer NOT NULL,
  max_levels_of_separation integer NOT NULL
);
CREATE INDEX concept_ancestor_idx ON vocab.concept_ancestor (ancestor_concept_id, descendant_concept_id);

CREATE TABLE vocab.drug_strength (
  drug_concept_id             integer NOT NULL,
  ingredient_concept_id       integer NOT NULL,
  amount_value                numeric,
  amount_unit_concept_id      integer,
  numerator_value             numeric,
  numerator_unit_concept_id   integer,
  denominator_value           numeric,
  denominator_unit_concept_id integer,
  box_size                    integer,
  valid_start_date            date    NOT NULL,
  valid_end_date              date    NOT NULL,
  invalid_reason              varchar(1)
);

GRANT USAGE ON SCHEMA vocab TO hdw_ml;
GRANT SELECT ON ALL TABLES IN SCHEMA vocab TO hdw_ml;
