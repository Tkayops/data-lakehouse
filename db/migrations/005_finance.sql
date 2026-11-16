-- 005 Finance. Links to clinical (encounter), claims, sales (customer) by real foreign keys.
SET ROLE hdw_owner;

CREATE TABLE finance.invoice (
  invoice_id   text PRIMARY KEY,
  patient_id   text REFERENCES core.patient,
  customer_id  text REFERENCES sales.customer,
  encounter_id text REFERENCES core.encounter,
  claim_id     text REFERENCES claims.claim,
  facility_id  text NOT NULL REFERENCES core.facility,
  issued_at    timestamptz NOT NULL,
  due_at       timestamptz,
  total        numeric(14, 2) NOT NULL,
  currency     char(3) NOT NULL,
  status       text NOT NULL CHECK (status IN ('draft', 'issued', 'paid', 'partially_paid', 'void')),
  loaded_at    timestamptz NOT NULL DEFAULT now(),
  CHECK (patient_id IS NOT NULL OR customer_id IS NOT NULL)
);
CREATE INDEX ON finance.invoice (patient_id);
CREATE INDEX ON finance.invoice (facility_id, issued_at);
CREATE INDEX ON finance.invoice (claim_id);

CREATE TABLE finance.payment (
  payment_id    text PRIMARY KEY,
  invoice_id    text NOT NULL REFERENCES finance.invoice ON DELETE CASCADE,
  remittance_id text REFERENCES claims.remittance,
  paid_at       timestamptz NOT NULL,
  amount        numeric(14, 2) NOT NULL,
  method        text NOT NULL CHECK (method IN ('cash', 'mobile_money', 'card', 'insurer', 'bank_transfer')),
  loaded_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON finance.payment (invoice_id);
CREATE INDEX ON finance.payment (paid_at);

CREATE TABLE finance.gl_entry (
  entry_id     text PRIMARY KEY,
  posted_on    date NOT NULL,
  account_code text NOT NULL,
  account_name text,
  cost_center  text NOT NULL,
  debit        numeric(14, 2) NOT NULL DEFAULT 0,
  credit       numeric(14, 2) NOT NULL DEFAULT 0,
  description  text,
  loaded_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON finance.gl_entry USING brin (posted_on);
CREATE INDEX ON finance.gl_entry (account_code, posted_on);

CREATE TABLE finance.budget (
  cost_center  text NOT NULL,
  month        date NOT NULL,
  account_code text NOT NULL,
  amount       numeric(14, 2) NOT NULL,
  loaded_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (cost_center, month, account_code)
);
