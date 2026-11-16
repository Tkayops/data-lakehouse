select a.asset_no as asset_id, a.facility_code as facility_id, a.asset_class, a.name, a.device_type, a.manufacturer, a.model,
       a.serial_no as serial_number, a.location, a.acquired_on, a.purchase_cost, a.status, a.risk_class,
       a.service_months as service_interval_months, a.next_service_due
from {{ source('erp', 'assets') }} a
