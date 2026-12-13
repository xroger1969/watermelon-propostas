-- Separate Watermelon tourism requests from car enquiries on the shared business WhatsApp.
-- No messages, requests, bookings, statuses or contacts are deleted.
ALTER TABLE public.watermelon_requests
  ADD COLUMN IF NOT EXISTS business_line text NOT NULL DEFAULT 'watermelon';

ALTER TABLE public.watermelon_requests
  ADD CONSTRAINT watermelon_requests_business_line_check
  CHECK (business_line IN ('watermelon', 'autovalor', 'unclassified'));

CREATE OR REPLACE FUNCTION watermelon_private.classify_whatsapp_business(
  p_text text, p_payload jsonb, p_contact_name text
)
RETURNS text LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog
AS $classification$
  WITH evidence AS (
    SELECT concat_ws(E'\n', p_text,
      p_payload #>> '{text,body}', p_payload #>> '{referral,headline}',
      p_payload #>> '{referral,body}', p_payload #>> '{referral,source_url}',
      p_payload #>> '{image,caption}', p_payload #>> '{video,caption}',
      p_payload #>> '{document,caption}') AS content,
      lower(coalesce(p_contact_name,'')) AS contact_name
  ), signals AS (
    SELECT
      (content ~* '\mwatermelon([[:space:]]+experiences|experiences[.]pt)\M') AS tourism,
      (content ~* '\m(auto[[:space:]]*valor(pt)?|samucar|standvirtual|eletrigo([.]pt)?)\M'
        OR content ~* '(^|[[:space:]])olá, tenho interesse nesta viatura:'
        OR contact_name ~* '(^|[^[:alnum:]])(www[.]samucar[.]pt|samucar[.]pt|autovalorpt)([^[:alnum:]]|$)') AS automotive
    FROM evidence
  )
  SELECT CASE WHEN tourism AND automotive THEN 'unclassified'
              WHEN tourism THEN 'watermelon'
              WHEN automotive THEN 'autovalor'
              ELSE NULL END
  FROM signals;
$classification$;

REVOKE ALL ON FUNCTION watermelon_private.classify_whatsapp_business(text,jsonb,text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION watermelon_private.init_request_business()
RETURNS trigger LANGUAGE plpgsql
SET search_path TO pg_catalog
AS $trigger$
BEGIN
  IF NEW.source = 'whatsapp' THEN
    NEW.business_line := 'unclassified';
  END IF;
  RETURN NEW;
END;
$trigger$;

CREATE TRIGGER watermelon_init_request_business
  BEFORE INSERT ON public.watermelon_requests
  FOR EACH ROW EXECUTE FUNCTION watermelon_private.init_request_business();

-- Preserve historic records; classify only explicit brand evidence.
UPDATE public.watermelon_requests r
SET business_line = coalesce((
  SELECT watermelon_private.classify_whatsapp_business(m.text_body, m.raw_payload, c.name)
  FROM public.watermelon_messages m
  WHERE m.request_id = r.id AND m.channel = 'whatsapp'
    AND m.direction = 'inbound' AND m.is_private = false
    AND watermelon_private.classify_whatsapp_business(m.text_body, m.raw_payload, c.name) IS NOT NULL
  ORDER BY coalesce(m.whatsapp_timestamp, m.created_at) DESC, m.id DESC
  LIMIT 1
), 'unclassified')
FROM public.watermelon_contacts c
WHERE c.id = r.contact_id AND r.source = 'whatsapp';

CREATE OR REPLACE FUNCTION watermelon_private.route_inbound_whatsapp_business()
RETURNS trigger LANGUAGE plpgsql
SET search_path TO pg_catalog
AS $trigger$
DECLARE
  v_source text;
  v_current text;
  v_contact_name text;
  v_signal text;
  v_next text;
BEGIN
  IF NEW.direction <> 'inbound' OR NEW.channel <> 'whatsapp'
     OR NEW.is_private IS DISTINCT FROM false OR NEW.request_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT r.source, r.business_line, c.name
  INTO v_source, v_current, v_contact_name
  FROM public.watermelon_requests r
  JOIN public.watermelon_contacts c ON c.id = r.contact_id
  WHERE r.id = NEW.request_id;

  IF v_source IS DISTINCT FROM 'whatsapp' THEN
    RETURN NEW;
  END IF;

  v_signal := watermelon_private.classify_whatsapp_business(NEW.text_body, NEW.raw_payload, v_contact_name);
  IF v_signal IS NULL THEN RETURN NEW; END IF;

  -- Conflicting explicit brands must be reviewed, never silently re-routed.
  v_next := CASE
    WHEN v_signal = 'unclassified' THEN 'unclassified'
    WHEN v_current = 'unclassified' THEN v_signal
    WHEN v_current = v_signal THEN v_current
    ELSE 'unclassified'
  END;

  IF v_next IS DISTINCT FROM v_current THEN
    UPDATE public.watermelon_requests
    SET business_line = v_next
    WHERE id = NEW.request_id AND business_line = v_current;
  END IF;
  RETURN NEW;
END;
$trigger$;

-- Alphabetical order: classify inbound BEFORE the existing push trigger.
CREATE TRIGGER watermelon_classify_inbound_business
  AFTER INSERT ON public.watermelon_messages
  FOR EACH ROW EXECUTE FUNCTION watermelon_private.route_inbound_whatsapp_business();

-- Previously notifications were muted solely by message text; respect classification too.
CREATE OR REPLACE FUNCTION watermelon_private.mute_autovalor_push(
  p_request_id uuid, p_phone_number_id text, p_text text, p_payload jsonb
)
RETURNS boolean LANGUAGE sql STABLE
SET search_path = pg_catalog
AS $mute$
  SELECT CASE WHEN r.business_line = 'autovalor' THEN true
              WHEN r.business_line = 'watermelon' THEN false
              ELSE coalesce(
                watermelon_private.whatsapp_push_brand(p_text,p_payload),
                (SELECT marker.brand
                 FROM public.watermelon_messages m
                 CROSS JOIN LATERAL
                   (SELECT watermelon_private.whatsapp_push_brand(m.text_body,m.raw_payload) AS brand) marker
                 WHERE m.request_id = p_request_id
                   AND m.phone_number_id IS NOT DISTINCT FROM p_phone_number_id
                   AND m.channel = 'whatsapp' AND m.direction = 'inbound'
                   AND marker.brand IS NOT NULL
                 ORDER BY m.created_at DESC, m.id DESC LIMIT 1),
                ''
              ) = 'autovalor'
         END
  FROM public.watermelon_requests r WHERE r.id = p_request_id;
$mute$;

REVOKE ALL ON FUNCTION watermelon_private.init_request_business() FROM PUBLIC;
REVOKE ALL ON FUNCTION watermelon_private.route_inbound_whatsapp_business() FROM PUBLIC;
REVOKE ALL ON FUNCTION watermelon_private.mute_autovalor_push(uuid,text,text,jsonb) FROM PUBLIC;