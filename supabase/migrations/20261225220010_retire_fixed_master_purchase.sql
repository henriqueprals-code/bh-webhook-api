set lock_timeout = '5s';
-- The old caller cannot validate the ad origin or use a per-dataset token.
-- Fail closed if an obsolete API deployment invokes this RPC.
create or replace function public.bryx_claim_master_purchase(p_order_code text, p_start_at timestamptz)
returns jsonb language sql set search_path = '' as $$ select null::jsonb $$;

