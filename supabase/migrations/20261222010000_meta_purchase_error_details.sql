alter table public.bryx_meta_purchase_deliveries
  add column if not exists meta_error_code integer,
  add column if not exists meta_error_subcode integer,
  add column if not exists meta_error_category text,
  add column if not exists meta_trace_id text;
