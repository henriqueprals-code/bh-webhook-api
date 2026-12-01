-- BRYX Connect: Master-only batched ingestion pilot.
-- Applied through migration batch_master_connect_ingestion_pilot.
-- Full scans, recent scans, page cursors, schedules, authorization and observation
-- timestamps keep their existing semantics. Other operations retain the old path.
-- Validate six equivalence cases with two replays each, plus invalid inputs.
-- Synthetic fixture writes are rolled back in subtransactions before activation.
-- Apply and validations:
BEGIN;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='20s';
CREATE OR REPLACE FUNCTION pg_temp.bryx_ingest_before(p_user_id uuid, p_connection_id uuid, p_events jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  connection_row public.bryx_connect_connections%ROWTYPE;
  event jsonb;
  v_lead_id uuid;
  observed timestamptz := clock_timestamp();
  processed integer := 0;
  v_fingerprint text;
BEGIN
  IF jsonb_typeof(p_events) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_events) > 100 THEN
    RAISE EXCEPTION 'Invalid batch' USING ERRCODE='22023';
  END IF;
  SELECT c.* INTO connection_row FROM public.bryx_connect_connections c
  JOIN public.bryx_memberships m ON m.user_id=c.user_id
  WHERE c.id=p_connection_id AND c.user_id=p_user_id AND c.provider='gowdy' AND m.active
  FOR UPDATE OF c;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';
  END IF;

  FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
    IF jsonb_typeof(event) IS DISTINCT FROM 'object'
      OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
      OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
      OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
      RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
    END IF;

    INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,
      first_observed_at,last_observed_at)
    VALUES(p_user_id,p_connection_id,event->>'phone',observed,observed)
    ON CONFLICT(user_id,connection_id,phone) DO UPDATE
      SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
    RETURNING id INTO v_lead_id;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    VALUES(p_user_id,p_connection_id,event->>'conversation_id',event->>'phone') ON CONFLICT DO NOTHING;

    IF event->>'ad_id' IS NOT NULL THEN
      v_fingerprint := event->>'fingerprint';
      IF COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(v_fingerprint,'') !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023';
      END IF;
      INSERT INTO public.bryx_connect_origins(user_id,lead_id,
        provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
      VALUES(p_user_id,v_lead_id,event->>'conversation_id',event->>'ad_id',
        event->>'click_id',event->>'source_app',v_fingerprint,observed)
      ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;
    END IF;
    processed := processed+1;
  END LOOP;
  UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
  RETURN jsonb_build_object('processed',processed);
END;
$function$
;
CREATE OR REPLACE FUNCTION pg_temp.bryx_ingest_after(p_user_id uuid, p_connection_id uuid, p_events jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  connection_row public.bryx_connect_connections%ROWTYPE;
  event jsonb;
  v_lead_id uuid;
  observed timestamptz := clock_timestamp();
  processed integer := 0;
  v_fingerprint text;
  v_lead_map jsonb;
BEGIN
  IF jsonb_typeof(p_events) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_events) > 100 THEN
    RAISE EXCEPTION 'Invalid batch' USING ERRCODE='22023';
  END IF;
  SELECT c.* INTO connection_row FROM public.bryx_connect_connections c
  JOIN public.bryx_memberships m ON m.user_id=c.user_id
  WHERE c.id=p_connection_id AND c.user_id=p_user_id AND c.provider='gowdy' AND m.active
  FOR UPDATE OF c;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';
  END IF;


  -- Master pilot: same events and timestamps; batch writes preserve first-wins duplicates.
  IF EXISTS(SELECT 1 FROM public.bryx_memberships WHERE user_id=p_user_id AND operation_slug='master') THEN
    FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
      IF jsonb_typeof(event) IS DISTINCT FROM 'object'
        OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
        OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
        RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
      END IF;
      IF event->>'ad_id' IS NOT NULL AND (
        COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(event->>'fingerprint','') !~ '^[a-f0-9]{64}$'
      ) THEN RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023'; END IF;
    END LOOP;

    WITH phones AS (
      SELECT DISTINCT x->>'phone' AS phone FROM jsonb_array_elements(p_events) x
    ), saved AS (
      INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,first_observed_at,last_observed_at)
      SELECT p_user_id,p_connection_id,phone,observed,observed FROM phones ORDER BY phone
      ON CONFLICT(user_id,connection_id,phone) DO UPDATE
        SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
      RETURNING phone,id
    )
    SELECT COALESCE(jsonb_object_agg(phone,id),'{}'::jsonb) INTO v_lead_map FROM saved;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    SELECT p_user_id,p_connection_id,x.event->>'conversation_id',x.event->>'phone'
    FROM (
      SELECT DISTINCT ON (value->>'conversation_id') value AS event,ord
      FROM jsonb_array_elements(p_events) WITH ORDINALITY e(value,ord)
      ORDER BY value->>'conversation_id',ord
    ) x ORDER BY x.ord
    ON CONFLICT DO NOTHING;

    INSERT INTO public.bryx_connect_origins(user_id,lead_id,provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
    SELECT p_user_id,(v_lead_map->>(x.event->>'phone'))::uuid,x.event->>'conversation_id',
      x.event->>'ad_id',x.event->>'click_id',x.event->>'source_app',x.event->>'fingerprint',observed
    FROM (
      SELECT DISTINCT ON (value->>'phone',value->>'fingerprint') value AS event,ord
      FROM jsonb_array_elements(p_events) WITH ORDINALITY e(value,ord)
      WHERE value->>'ad_id' IS NOT NULL
      ORDER BY value->>'phone',value->>'fingerprint',ord
    ) x ORDER BY x.ord
    ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;

    UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
    RETURN jsonb_build_object('processed',jsonb_array_length(p_events));
  END IF;

  FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
    IF jsonb_typeof(event) IS DISTINCT FROM 'object'
      OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
      OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
      OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
      RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
    END IF;

    INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,
      first_observed_at,last_observed_at)
    VALUES(p_user_id,p_connection_id,event->>'phone',observed,observed)
    ON CONFLICT(user_id,connection_id,phone) DO UPDATE
      SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
    RETURNING id INTO v_lead_id;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    VALUES(p_user_id,p_connection_id,event->>'conversation_id',event->>'phone') ON CONFLICT DO NOTHING;

    IF event->>'ad_id' IS NOT NULL THEN
      v_fingerprint := event->>'fingerprint';
      IF COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(v_fingerprint,'') !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023';
      END IF;
      INSERT INTO public.bryx_connect_origins(user_id,lead_id,
        provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
      VALUES(p_user_id,v_lead_id,event->>'conversation_id',event->>'ad_id',
        event->>'click_id',event->>'source_app',v_fingerprint,observed)
      ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;
    END IF;
    processed := processed+1;
  END LOOP;
  UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
  RETURN jsonb_build_object('processed',processed);
END;
$function$
;
CREATE FUNCTION pg_temp.bryx_ingest_snapshot(p_user uuid,p_connection uuid,p_events jsonb) RETURNS jsonb LANGUAGE sql SET search_path='' AS $snapshot$
 SELECT jsonb_build_object(
  'leads',(SELECT coalesce(jsonb_agg(jsonb_build_object('phone',l.phone,'first_message_at',l.first_message_at) ORDER BY l.phone),'[]'::jsonb)
   FROM public.bryx_connect_leads l WHERE l.user_id=p_user AND l.connection_id=p_connection AND l.phone IN(SELECT value->>'phone' FROM jsonb_array_elements(p_events))),
  'jobs',(SELECT coalesce(jsonb_agg(jsonb_build_object('conversation',j.conversation_id,'phone',j.phone,'complete',j.complete) ORDER BY j.conversation_id),'[]'::jsonb)
   FROM bryx_connect_private.first_message_jobs j WHERE j.user_id=p_user AND j.connection_id=p_connection AND j.conversation_id IN(SELECT value->>'conversation_id' FROM jsonb_array_elements(p_events))),
  'origins',(SELECT coalesce(jsonb_agg(jsonb_build_object('phone',l.phone,'conversation',o.provider_conversation_id,'ad',o.ad_id,'click',o.click_id,'source',o.source_app,'fingerprint',o.fingerprint) ORDER BY l.phone,o.fingerprint),'[]'::jsonb)
   FROM public.bryx_connect_origins o JOIN public.bryx_connect_leads l ON l.user_id=o.user_id AND l.id=o.lead_id
   WHERE l.user_id=p_user AND l.connection_id=p_connection AND o.fingerprint IN(SELECT value->>'fingerprint' FROM jsonb_array_elements(p_events)))
 );
$snapshot$;
DO $tests$
DECLARE u uuid;c uuid;inbox text;existing_phone text;events jsonb;seed jsonb;baseline jsonb;candidate jsonb;receipt jsonb;
 original_first timestamptz;started timestamptz;case_no int;variant int;replay int;code text;before_updates bigint;after_updates bigint;
BEGIN
 SELECT m.user_id,x.id,x.external_inbox_id INTO u,c,inbox FROM public.bryx_memberships m JOIN public.bryx_connect_connections x ON x.user_id=m.user_id
 WHERE m.operation_slug='master' AND m.active AND x.provider='gowdy' AND x.status='connected' AND x.deleted_at IS NULL ORDER BY x.id LIMIT 1;
 IF u IS NULL THEN RAISE EXCEPTION 'No Master connection for ingestion validation';END IF;
 SELECT phone,first_observed_at INTO existing_phone,original_first FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c ORDER BY id LIMIT 1;
 IF existing_phone IS NULL THEN RAISE EXCEPTION 'No existing lead for validation';END IF;
 IF EXISTS(SELECT 1 FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c AND phone IN('000000000000001','000000000000002')) THEN RAISE EXCEPTION 'Fixture phone collision';END IF;
 IF EXISTS(SELECT 1 FROM bryx_connect_private.first_message_jobs WHERE user_id=u AND connection_id=c AND conversation_id LIKE '99999999999999999999999999999999999%') THEN RAISE EXCEPTION 'Fixture conversation collision';END IF;

 FOR case_no IN 1..6 LOOP
  seed:=jsonb_build_object('inbox_id',inbox,'phone','000000000000001','conversation_id','99999999999999999999999999999999999001');
  IF case_no=1 THEN events:='[]'::jsonb;
  ELSIF case_no=2 THEN events:=jsonb_build_array(seed);
  ELSIF case_no=3 THEN events:=jsonb_build_array(seed||jsonb_build_object('phone',existing_phone));
  ELSIF case_no=4 THEN
   events:=jsonb_build_array(seed||jsonb_build_object('ad_id','123456789','source_app','facebook','fingerprint',repeat('a',64),'click_id','first'),
    seed||jsonb_build_object('ad_id','123456790','source_app','instagram','fingerprint',repeat('a',64),'click_id','duplicate'),
    seed||jsonb_build_object('conversation_id','99999999999999999999999999999999999002','ad_id','123456791','source_app','instagram','fingerprint',repeat('b',64)));
  ELSIF case_no=5 THEN
   events:=jsonb_build_array(seed,seed||jsonb_build_object('phone','000000000000002'));
  ELSE
   SELECT jsonb_agg(seed||jsonb_build_object('phone',CASE WHEN n%2=0 THEN '000000000000001' ELSE '000000000000002' END,
    'conversation_id','99999999999999999999999999999999999'||lpad((n%10)::text,3,'0'),
    'ad_id',(123456789+n%3)::text,'source_app','facebook','fingerprint',encode(extensions.digest((n%3)::text,'sha256'),'hex')) ORDER BY n)
   INTO events FROM generate_series(1,100) n;
  END IF;
  FOR variant IN 1..2 LOOP
   started:=clock_timestamp();
   BEGIN
    FOR replay IN 1..2 LOOP
     IF variant=1 THEN receipt:=pg_temp.bryx_ingest_before(u,c,events);
     ELSE receipt:=pg_temp.bryx_ingest_after(u,c,events);END IF;
     IF receipt IS DISTINCT FROM jsonb_build_object('processed',jsonb_array_length(events)) THEN RAISE EXCEPTION 'Processed count differs';END IF;
    END LOOP;
    IF EXISTS(SELECT 1 FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c AND phone IN(SELECT value->>'phone' FROM jsonb_array_elements(events)) AND last_observed_at<started) THEN RAISE EXCEPTION 'Observation time did not advance';END IF;
    IF EXISTS(SELECT 1 FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c AND phone=existing_phone AND first_observed_at IS DISTINCT FROM original_first) THEN RAISE EXCEPTION 'Existing first observation changed';END IF;
    IF EXISTS(SELECT 1 FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c AND phone IN('000000000000001','000000000000002') AND (first_observed_at<started OR first_observed_at>last_observed_at)) THEN RAISE EXCEPTION 'New lead observation invalid';END IF;
    IF NOT EXISTS(SELECT 1 FROM public.bryx_connect_connections WHERE id=c AND user_id=u AND last_checked_at>=started) THEN RAISE EXCEPTION 'Connection freshness not updated';END IF;
    candidate:=pg_temp.bryx_ingest_snapshot(u,c,events);
    IF variant=1 THEN baseline:=candidate;
    ELSIF candidate IS DISTINCT FROM baseline THEN RAISE EXCEPTION 'Ingestion equivalence failed for case %',case_no;END IF;
    RAISE EXCEPTION USING ERRCODE='ZX001',MESSAGE='rollback fixture';
   EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
   END;
  END LOOP;
 END LOOP;
 -- Invalid event late in the batch must roll back the entire call.
 events:=jsonb_build_array(seed,seed||jsonb_build_object('inbox_id',inbox||'-wrong'));
 code:=NULL;
 BEGIN PERFORM pg_temp.bryx_ingest_after(u,c,events);
 EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS code=RETURNED_SQLSTATE;END;
 IF code IS DISTINCT FROM '22023' THEN RAISE EXCEPTION 'Invalid inbox was not rejected';END IF;
 events:=jsonb_build_array(seed||jsonb_build_object('ad_id','bad','fingerprint',repeat('a',64)));
 code:=NULL;
 BEGIN PERFORM pg_temp.bryx_ingest_after(u,c,events);
 EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS code=RETURNED_SQLSTATE;END;
 IF code IS DISTINCT FROM '22023' THEN RAISE EXCEPTION 'Invalid origin was not rejected';END IF;
 IF EXISTS(SELECT 1 FROM public.bryx_connect_leads WHERE user_id=u AND connection_id=c AND phone IN('000000000000001','000000000000002')) THEN RAISE EXCEPTION 'Fixture data survived rollback';END IF;
END;$tests$;
DROP FUNCTION pg_temp.bryx_ingest_snapshot(uuid,uuid,jsonb);
DROP FUNCTION pg_temp.bryx_ingest_before(uuid,uuid,jsonb);
DROP FUNCTION pg_temp.bryx_ingest_after(uuid,uuid,jsonb);
CREATE OR REPLACE FUNCTION public.bryx_connect_ingest_gowdy(p_user_id uuid, p_connection_id uuid, p_events jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  connection_row public.bryx_connect_connections%ROWTYPE;
  event jsonb;
  v_lead_id uuid;
  observed timestamptz := clock_timestamp();
  processed integer := 0;
  v_fingerprint text;
  v_lead_map jsonb;
BEGIN
  IF jsonb_typeof(p_events) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_events) > 100 THEN
    RAISE EXCEPTION 'Invalid batch' USING ERRCODE='22023';
  END IF;
  SELECT c.* INTO connection_row FROM public.bryx_connect_connections c
  JOIN public.bryx_memberships m ON m.user_id=c.user_id
  WHERE c.id=p_connection_id AND c.user_id=p_user_id AND c.provider='gowdy' AND m.active
  FOR UPDATE OF c;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';
  END IF;


  -- Master pilot: same events and timestamps; batch writes preserve first-wins duplicates.
  IF EXISTS(SELECT 1 FROM public.bryx_memberships WHERE user_id=p_user_id AND operation_slug='master') THEN
    FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
      IF jsonb_typeof(event) IS DISTINCT FROM 'object'
        OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
        OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
        RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
      END IF;
      IF event->>'ad_id' IS NOT NULL AND (
        COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(event->>'fingerprint','') !~ '^[a-f0-9]{64}$'
      ) THEN RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023'; END IF;
    END LOOP;

    WITH phones AS (
      SELECT DISTINCT x->>'phone' AS phone FROM jsonb_array_elements(p_events) x
    ), saved AS (
      INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,first_observed_at,last_observed_at)
      SELECT p_user_id,p_connection_id,phone,observed,observed FROM phones ORDER BY phone
      ON CONFLICT(user_id,connection_id,phone) DO UPDATE
        SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
      RETURNING phone,id
    )
    SELECT COALESCE(jsonb_object_agg(phone,id),'{}'::jsonb) INTO v_lead_map FROM saved;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    SELECT p_user_id,p_connection_id,x.event->>'conversation_id',x.event->>'phone'
    FROM (
      SELECT DISTINCT ON (value->>'conversation_id') value AS event,ord
      FROM jsonb_array_elements(p_events) WITH ORDINALITY e(value,ord)
      ORDER BY value->>'conversation_id',ord
    ) x ORDER BY x.ord
    ON CONFLICT DO NOTHING;

    INSERT INTO public.bryx_connect_origins(user_id,lead_id,provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
    SELECT p_user_id,(v_lead_map->>(x.event->>'phone'))::uuid,x.event->>'conversation_id',
      x.event->>'ad_id',x.event->>'click_id',x.event->>'source_app',x.event->>'fingerprint',observed
    FROM (
      SELECT DISTINCT ON (value->>'phone',value->>'fingerprint') value AS event,ord
      FROM jsonb_array_elements(p_events) WITH ORDINALITY e(value,ord)
      WHERE value->>'ad_id' IS NOT NULL
      ORDER BY value->>'phone',value->>'fingerprint',ord
    ) x ORDER BY x.ord
    ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;

    UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
    RETURN jsonb_build_object('processed',jsonb_array_length(p_events));
  END IF;

  FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
    IF jsonb_typeof(event) IS DISTINCT FROM 'object'
      OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
      OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
      OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
      RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
    END IF;

    INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,
      first_observed_at,last_observed_at)
    VALUES(p_user_id,p_connection_id,event->>'phone',observed,observed)
    ON CONFLICT(user_id,connection_id,phone) DO UPDATE
      SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
    RETURNING id INTO v_lead_id;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    VALUES(p_user_id,p_connection_id,event->>'conversation_id',event->>'phone') ON CONFLICT DO NOTHING;

    IF event->>'ad_id' IS NOT NULL THEN
      v_fingerprint := event->>'fingerprint';
      IF COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(v_fingerprint,'') !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023';
      END IF;
      INSERT INTO public.bryx_connect_origins(user_id,lead_id,
        provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
      VALUES(p_user_id,v_lead_id,event->>'conversation_id',event->>'ad_id',
        event->>'click_id',event->>'source_app',v_fingerprint,observed)
      ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;
    END IF;
    processed := processed+1;
  END LOOP;
  UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
  RETURN jsonb_build_object('processed',processed);
END;
$function$
;
COMMIT;

-- Rollback: run only the following original function statement.
/*
CREATE OR REPLACE FUNCTION public.bryx_connect_ingest_gowdy(p_user_id uuid, p_connection_id uuid, p_events jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  connection_row public.bryx_connect_connections%ROWTYPE;
  event jsonb;
  v_lead_id uuid;
  observed timestamptz := clock_timestamp();
  processed integer := 0;
  v_fingerprint text;
BEGIN
  IF jsonb_typeof(p_events) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_events) > 100 THEN
    RAISE EXCEPTION 'Invalid batch' USING ERRCODE='22023';
  END IF;
  SELECT c.* INTO connection_row FROM public.bryx_connect_connections c
  JOIN public.bryx_memberships m ON m.user_id=c.user_id
  WHERE c.id=p_connection_id AND c.user_id=p_user_id AND c.provider='gowdy' AND m.active
  FOR UPDATE OF c;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Connection unavailable' USING ERRCODE='42501';
  END IF;

  FOR event IN SELECT value FROM jsonb_array_elements(p_events) LOOP
    IF jsonb_typeof(event) IS DISTINCT FROM 'object'
      OR COALESCE(event->>'inbox_id','') <> connection_row.external_inbox_id
      OR COALESCE(event->>'conversation_id','') !~ '^[0-9]{1,40}$'
      OR COALESCE(event->>'phone','') !~ '^[0-9]{8,15}$' THEN
      RAISE EXCEPTION 'Invalid event or inbox' USING ERRCODE='22023';
    END IF;

    INSERT INTO public.bryx_connect_leads(user_id,connection_id,phone,
      first_observed_at,last_observed_at)
    VALUES(p_user_id,p_connection_id,event->>'phone',observed,observed)
    ON CONFLICT(user_id,connection_id,phone) DO UPDATE
      SET last_observed_at=GREATEST(bryx_connect_leads.last_observed_at,EXCLUDED.last_observed_at)
    RETURNING id INTO v_lead_id;

    INSERT INTO bryx_connect_private.first_message_jobs(user_id,connection_id,conversation_id,phone)
    VALUES(p_user_id,p_connection_id,event->>'conversation_id',event->>'phone') ON CONFLICT DO NOTHING;

    IF event->>'ad_id' IS NOT NULL THEN
      v_fingerprint := event->>'fingerprint';
      IF COALESCE(event->>'ad_id','') !~ '^[0-9]{1,40}$'
        OR COALESCE(v_fingerprint,'') !~ '^[a-f0-9]{64}$' THEN
        RAISE EXCEPTION 'Invalid origin' USING ERRCODE='22023';
      END IF;
      INSERT INTO public.bryx_connect_origins(user_id,lead_id,
        provider_conversation_id,ad_id,click_id,source_app,fingerprint,observed_at)
      VALUES(p_user_id,v_lead_id,event->>'conversation_id',event->>'ad_id',
        event->>'click_id',event->>'source_app',v_fingerprint,observed)
      ON CONFLICT(user_id,lead_id,fingerprint) DO NOTHING;
    END IF;
    processed := processed+1;
  END LOOP;
  UPDATE public.bryx_connect_connections SET last_checked_at=observed
    WHERE id=p_connection_id AND user_id=p_user_id;
  RETURN jsonb_build_object('processed',processed);
END;
$function$
;
*/
