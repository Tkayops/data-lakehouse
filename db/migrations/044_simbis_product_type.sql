-- Expose product_type on staging.simbis_products so core.product can map SIMBIS items onto the warehouse's
-- category vocabulary (drug / supply / service / package). The source categoryname (for example LABORATORY)
-- is not in that vocabulary, and the publish step's CHECK constraint rejected it.
-- The new column is appended last, so CREATE OR REPLACE VIEW keeps the existing columns and grants.
SET ROLE hdw_owner;
CREATE OR REPLACE VIEW staging.simbis_products AS
SELECT DISTINCT ON (itemcode)
       'SMB-' || itemcode AS product_id, nullif(trim(itemname), '') AS name,
       nullif(trim(category), '') AS category, null::text AS atc_code,
       nullif(trim(unit), '') AS unit, list_price,
       product_type
FROM staging.simbis_product
ORDER BY itemcode, (product_type = 'drug') DESC, product_type;
RESET ROLE;
