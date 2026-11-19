select a.asset_no as asset_id, a.facility_code as facility_id, a.asset_class, a.name, a.device_type, a.manufacturer, a.model,
       a.serial_no as serial_number, a.location, a.acquired_on, a.purchase_cost, a.status, a.risk_class,
       a.service_months as service_interval_months, a.next_service_due
from {{ source('erp', 'assets') }} a
union all
-- SIMBIS fixed assets (migration 039).
select asset_id, facility_id, asset_class, name, device_type, manufacturer, model, serial_number, location,
       acquired_on, purchase_cost, status, risk_class, service_interval_months, next_service_due
from {{ source('simbis', 'assets') }}
