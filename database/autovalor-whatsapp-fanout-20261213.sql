-- Additive, fail-open WhatsApp forwarding to the independent AutoValorPT inbox.
-- Does not modify the existing Meta webhook, tourism CRM, reservations, or message rows.
-- DISABLED by default until the destination and authentication are verified.

CREATE TABLE IF NOT EXISTS watermelon_private.autovalor_whatsapp_bridge_config (
  id integer PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  enabled boolean NOT NULL DEFAULT false,
  destination_url text NOT NULL DEFAULT 'https://ciyycnjxteqpphgbkneg.supabase.co/functions/v1/autovalor-whatsapp-bridge',
  bearer_token text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (bearer_token IS NULL OR char_length(bearer_token) BETWEEN 48 AND 200)
);
INSERT INTO watermelon_private.autovalor_whatsapp_bridge_config(id, enabled)
VALUES (1, false) ON CONFLICT(id) DO NOTHING;
REVOKE ALL ON watermelon_private.autovalor_whatsapp_bridge_config FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS watermelon_private.autovalor_whatsapp_bridge_outbox (
  message_id uuid PRIMARY KEY REFERENCES public.watermelon_messages(id) ON DELETE CASCADE,
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','queued','delivered')),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 12),
  last_net_request_id bigint,
  last_attempt_at timestamptz,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  outcome_code text
);
CREATE INDEX IF NOT EXISTS autovalor_whatsapp_bridge_outbox_retry_idx
  ON watermelon_private.autovalor_whatsapp_bridge_outbox(state,next_attempt_at,last_attempt_at);
REVOKE ALL ON watermelon_private.autovalor_whatsapp_bridge_outbox FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION watermelon_private.autovalor_whatsapp_bridge_dispatch(p_message_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, watermelon_private, net
AS $dispatch$
DECLARE
  v_config watermelon_private.autovalor_whatsapp_bridge_config%ROWTYPE;
  v_record RECORD;
  v_outbox watermelon_private.autovalor_whatsapp_bridge_outbox%ROWTYPE;
  v_net_request_id bigint;
BEGIN
  SELECT * INTO v_config FROM watermelon_private.autovalor_whatsapp_bridge_config WHERE id = 1;
  IF NOT FOUND OR NOT v_config.enabled OR length(coalesce(v_config.bearer_token,'')) < 48 THEN RETURN; END IF;

  SELECT m.id, m.whatsapp_message_id, m.text_body, m.message_type,
         m.from_phone, coalesce(m.whatsapp_timestamp,m.created_at) AS occurred_at,
         r.reference, c.name
    INTO v_record
    FROM public.watermelon_messages m
    JOIN public.watermelon_requests r ON r.id=m.request_id
    JOIN public.watermelon_contacts c ON c.id=m.contact_id
   WHERE m.id = p_message_id
     AND m.channel='whatsapp' AND m.direction='inbound'
     AND m.is_private=false AND r.is_private=false AND c.is_private=false
     AND r.source='whatsapp' AND r.business_line='autovalor'
     AND m.whatsapp_message_id IS NOT NULL
     AND m.from_phone ~ '^[0-9]{8,15}$';
  IF NOT FOUND THEN RETURN; END IF;

  INSERT INTO watermelon_private.autovalor_whatsapp_bridge_outbox(message_id)
  VALUES (p_message_id) ON CONFLICT DO NOTHING;
  SELECT * INTO v_outbox FROM watermelon_private.autovalor_whatsapp_bridge_outbox
   WHERE message_id=p_message_id FOR UPDATE;
  IF v_outbox.state <> 'pending' OR v_outbox.attempts >= 10 OR v_outbox.next_attempt_at > now() THEN RETURN; END IF;

  SELECT net.http_post(
    url := v_config.destination_url,
    headers := jsonb_build_object('content-type','application/json','x-bridge-token',v_config.bearer_token),
    body := jsonb_build_object(
      'message_id', v_record.whatsapp_message_id,
      'request_ref', v_record.reference,
      'contact_name', v_record.name,
      'sender_phone', v_record.from_phone,
      'message_text', v_record.text_body,
      'message_type', v_record.message_type,
      'occurred_at', v_record.occurred_at
    ),
    timeout_milliseconds := 9000
  ) INTO v_net_request_id;

  UPDATE watermelon_private.autovalor_whatsapp_bridge_outbox
     SET state='queued', attempts=attempts+1, last_net_request_id=v_net_request_id,
         last_attempt_at=now(), outcome_code=NULL
   WHERE message_id=p_message_id;
EXCEPTION WHEN OTHERS THEN
  -- Never turn a valid customer inbound into a failed original WhatsApp webhook.
  UPDATE watermelon_private.autovalor_whatsapp_bridge_outbox
     SET state='pending', next_attempt_at=now()+interval '2 minutes',
         outcome_code='dispatch_error'
   WHERE message_id=p_message_id AND state<>'delivered';
END;
$dispatch$;

CREATE OR REPLACE FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_message()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $trigger$
BEGIN
  IF NEW.channel='whatsapp' AND NEW.direction='inbound' AND NEW.is_private=false THEN
    PERFORM watermelon_private.autovalor_whatsapp_bridge_dispatch(NEW.id);
  END IF;
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN RETURN NEW;
END;
$trigger$;

-- Runs after watermelon_classify_inbound_business, without altering the existing webhook.
CREATE TRIGGER watermelon_route_automotive_inbound
AFTER INSERT ON public.watermelon_messages
FOR EACH ROW EXECUTE FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_message();

CREATE OR REPLACE FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_classification()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $trigger$
DECLARE v_msg RECORD;
BEGIN
  IF OLD.business_line IS DISTINCT FROM NEW.business_line AND NEW.business_line='autovalor' THEN
    FOR v_msg IN
      SELECT id FROM public.watermelon_messages
       WHERE request_id=NEW.id AND channel='whatsapp' AND direction='inbound' AND is_private=false
       ORDER BY created_at ASC LIMIT 150
    LOOP
      PERFORM watermelon_private.autovalor_whatsapp_bridge_dispatch(v_msg.id);
    END LOOP;
  END IF;
  RETURN NEW;
EXCEPTION WHEN OTHERS THEN RETURN NEW;
END;
$trigger$;

CREATE TRIGGER watermelon_route_automotive_classification
AFTER UPDATE OF business_line ON public.watermelon_requests
FOR EACH ROW EXECUTE FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_classification();

CREATE OR REPLACE FUNCTION watermelon_private.autovalor_whatsapp_bridge_reconcile(p_batch integer DEFAULT 40)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, watermelon_private, net
AS $reconcile$
DECLARE
  v_record RECORD;
  v_status_code integer;
  v_timed_out boolean;
  v_outcome text;
  v_checked integer := 0;
  v_delivered integer := 0;
  v_retried integer := 0;
BEGIN
  FOR v_record IN
    SELECT message_id, last_net_request_id, last_attempt_at
      FROM watermelon_private.autovalor_whatsapp_bridge_outbox
     WHERE state='queued' AND last_attempt_at < now()-interval '30 seconds'
     ORDER BY last_attempt_at ASC LIMIT least(greatest(p_batch,1),100)
  LOOP
    v_checked := v_checked+1;
    SELECT resp.status_code,resp.timed_out
      INTO v_status_code,v_timed_out
      FROM net._http_response resp WHERE resp.id=v_record.last_net_request_id;
    IF v_status_code BETWEEN 200 AND 299 AND v_timed_out IS DISTINCT FROM true THEN
      UPDATE watermelon_private.autovalor_whatsapp_bridge_outbox
         SET state='delivered',delivered_at=now(),outcome_code='accepted'
       WHERE message_id=v_record.message_id AND state='queued'
         AND last_net_request_id=v_record.last_net_request_id;
      v_delivered := v_delivered+1;
    ELSIF v_record.last_attempt_at < now()-interval '2 minutes' THEN
      UPDATE watermelon_private.autovalor_whatsapp_bridge_outbox
         SET state='pending',next_attempt_at=now()+interval '1 minute',
             outcome_code=CASE WHEN v_status_code IS NULL THEN 'no_response'
                WHEN v_timed_out=true THEN 'timeout'
                ELSE 'http_error' END
       WHERE message_id=v_record.message_id AND state='queued'
         AND last_net_request_id=v_record.last_net_request_id;
    END IF;
  END LOOP;
  FOR v_record IN
    SELECT message_id
      FROM watermelon_private.autovalor_whatsapp_bridge_outbox
     WHERE state='pending' AND attempts<10 AND next_attempt_at<=now()
     ORDER BY next_attempt_at ASC LIMIT least(greatest(p_batch,1),100)
  LOOP
    PERFORM watermelon_private.autovalor_whatsapp_bridge_dispatch(v_record.message_id);
    v_retried := v_retried+1;
  END LOOP;
  RETURN jsonb_build_object('checked',v_checked,'delivered',v_delivered,'dispatched',v_retried);
END;
$reconcile$;

REVOKE ALL ON FUNCTION watermelon_private.autovalor_whatsapp_bridge_dispatch(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION watermelon_private.autovalor_whatsapp_bridge_reconcile(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_message() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION watermelon_private.autovalor_whatsapp_bridge_on_classification() FROM PUBLIC, anon, authenticated;

-- Enable later only after destination, endpoint and two separate secrets are verified.
