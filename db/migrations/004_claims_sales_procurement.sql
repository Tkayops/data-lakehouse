-- 004 Claims, sales and procurement.
SET ROLE hdw_owner;

CREATE TABLE claims.coverage (
  coverage_id   text PRIMARY KEY,
  patient_id    text NOT NULL REFERENCES core.patient,
  payer_org     text NOT NULL REFERENCES core.organization,
  plan_name     text,
  member_number text,
  start_date    date NOT NULL,
  end_date      date,
  status        text NOT NULL CHECK (status IN ('active', 'cancelled', 'expired')),
  loaded_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON claims.coverage (patient_id);
CREATE INDEX ON claims.coverage (payer_org);

CREATE TABLE claims.claim (
  claim_id           text PRIMARY KEY,
  patient_id         text NOT NULL REFERENCES core.patient,
  coverage_id        text REFERENCES claims.coverage,
  payer_org          text NOT NULL REFERENCES core.organization,
  encounter_id       text REFERENCES core.encounter,
  facility_id        text NOT NULL REFERENCES core.facility,
  submitted_at       timestamptz NOT NULL,
  status             text NOT NULL CHECK (status IN ('submitted', 'approved', 'partial', 'denied', 'paid')),
  total_billed       numeric(14, 2) NOT NULL CHECK (total_billed >= 0),
  total_approved     numeric(14, 2) CHECK (total_approved >= 0),
  denial_reason      text,
  confidentiality    char(1) NOT NULL DEFAULT 'N' CHECK (confidentiality IN ('N', 'R', 'V')),
  sensitivity        text[] NOT NULL DEFAULT '{}',
  source_recorded_at timestamptz,
  loaded_at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON claims.claim (patient_id);
CREATE INDEX ON claims.claim (payer_org, submitted_at);
CREATE INDEX ON claims.claim (encounter_id);
CREATE INDEX ON claims.claim (facility_id, submitted_at);

CREATE TABLE claims.claim_line (
  claim_id     text NOT NULL REFERENCES claims.claim ON DELETE CASCADE,
  line_no      smallint NOT NULL,
  product_id   text REFERENCES core.product,
  icd10_code   text,
  service_date date,
  quantity     numeric(10, 2) NOT NULL DEFAULT 1,
  billed       numeric(14, 2) NOT NULL,
  approved     numeric(14, 2),
  loaded_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (claim_id, line_no)
);

CREATE TABLE claims.remittance (
  remittance_id text PRIMARY KEY,
  claim_id      text NOT NULL REFERENCES claims.claim ON DELETE CASCADE,
  payer_org     text NOT NULL REFERENCES core.organization,
  paid_at       timestamptz NOT NULL,
  amount        numeric(14, 2) NOT NULL,
  loaded_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON claims.remittance (claim_id);

CREATE TABLE sales.customer (
  customer_id   text PRIMARY KEY,
  name          text NOT NULL,
  customer_type text NOT NULL CHECK (customer_type IN ('corporate', 'insurer', 'retail', 'government')),
  org_id        text REFERENCES core.organization,
  region        text,
  loaded_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE sales.sales_order (
  order_id    text PRIMARY KEY,
  customer_id text NOT NULL REFERENCES sales.customer,
  ordered_at  timestamptz NOT NULL,
  channel     text NOT NULL CHECK (channel IN ('direct', 'online', 'pharmacy', 'partner')),
  status      text NOT NULL CHECK (status IN ('open', 'fulfilled', 'cancelled')),
  total       numeric(14, 2) NOT NULL,
  loaded_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON sales.sales_order (customer_id);
CREATE INDEX ON sales.sales_order (ordered_at);

CREATE TABLE sales.order_line (
  order_id   text NOT NULL REFERENCES sales.sales_order ON DELETE CASCADE,
  line_no    smallint NOT NULL,
  product_id text NOT NULL REFERENCES core.product,
  quantity   numeric(10, 2) NOT NULL,
  unit_price numeric(12, 2) NOT NULL,
  loaded_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (order_id, line_no)
);
CREATE INDEX ON sales.order_line (product_id);

CREATE TABLE procurement.purchase_order (
  po_id       text PRIMARY KEY,
  vendor_id   text NOT NULL REFERENCES core.vendor,
  facility_id text NOT NULL REFERENCES core.facility,
  ordered_at  timestamptz NOT NULL,
  status      text NOT NULL CHECK (status IN ('draft', 'sent', 'partially_received', 'received', 'cancelled')),
  total       numeric(14, 2) NOT NULL,
  loaded_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON procurement.purchase_order (vendor_id);
CREATE INDEX ON procurement.purchase_order (facility_id, ordered_at);

CREATE TABLE procurement.po_line (
  po_id      text NOT NULL REFERENCES procurement.purchase_order ON DELETE CASCADE,
  line_no    smallint NOT NULL,
  product_id text NOT NULL REFERENCES core.product,
  quantity   numeric(10, 2) NOT NULL,
  unit_cost  numeric(12, 2) NOT NULL,
  loaded_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (po_id, line_no)
);
CREATE INDEX ON procurement.po_line (product_id);

CREATE TABLE procurement.goods_receipt (
  receipt_id  text PRIMARY KEY,
  po_id       text NOT NULL REFERENCES procurement.purchase_order ON DELETE CASCADE,
  received_at timestamptz NOT NULL,
  is_complete boolean NOT NULL,
  loaded_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ON procurement.goods_receipt (po_id);

CREATE TABLE procurement.stock_level (
  facility_id   text NOT NULL REFERENCES core.facility,
  product_id    text NOT NULL REFERENCES core.product,
  as_of         date NOT NULL,
  on_hand       numeric(12, 2) NOT NULL,
  reorder_point numeric(12, 2),
  loaded_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (facility_id, product_id, as_of)
);
