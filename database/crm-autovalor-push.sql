-- The tourism and automotive businesses share one WhatsApp number. Use explicit
-- business markers; free-form text inherits the last marked inbound in its request.
create or replace function watermelon_private.whatsapp_push_brand(p_text text, p_payload jsonb)
returns text
language sql immutable
set search_path = pg_catalog
as $brand$
  with evidence as (
    select concat_ws(E'\n', p_text, p_payload #>> '{text,body}',
                     p_payload #>> '{referral,headline}', p_payload #>> '{referral,body}',
                     p_payload #>> '{referral,source_url}', p_payload #>> '{image,caption}',
                     p_payload #>> '{video,caption}', p_payload #>> '{document,caption}') as content
  )
  select case
    when content ~* '\mwatermelon([[:space:]]+experiences|experiences[.]pt)\M' then 'watermelon'
    when content ~* '\m(auto[[:space:]]*valor(pt)?|samucar|standvirtual)\M'
      or content ~* '(^|[[:space:]])olá, tenho interesse nesta viatura:'
      then 'autovalor'
  end
  from evidence
$brand$;

create or replace function watermelon_private.mute_autovalor_push(
  p_request_id uuid, p_phone_number_id text, p_text text, p_payload jsonb
)
returns boolean
language sql stable
set search_path = pg_catalog
as $mute$
  select coalesce(
    watermelon_private.whatsapp_push_brand(p_text, p_payload),
    (select marker.brand
       from public.watermelon_messages m
       cross join lateral (select watermelon_private.whatsapp_push_brand(m.text_body, m.raw_payload) as brand) marker
      where m.request_id = p_request_id
        and m.phone_number_id is not distinct from p_phone_number_id
        and m.channel = 'whatsapp' and m.direction = 'inbound'
        and marker.brand is not null
      order by m.created_at desc, m.id desc
      limit 1),
    ''
  ) = 'autovalor'
$mute$;

revoke all on function watermelon_private.whatsapp_push_brand(text, jsonb) from public;
revoke all on function watermelon_private.mute_autovalor_push(uuid, text, text, jsonb) from public;

CREATE OR REPLACE FUNCTION watermelon_private.enqueue_push_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'watermelon_private', 'extensions', 'auth'
AS $function$
declare
  v_secret text;
  v_event text;
  v_request_id uuid;
  v_text text;
  v_detail text;
  v_should_send boolean := false;
  v_actor_email text := lower(coalesce(auth.jwt()->>'email',''));
  v_is_admin boolean := false;
begin
  select exists (
    select 1
    from watermelon_private.admins a
    where a.email = v_actor_email
  ) into v_is_admin;

  select internal_secret into v_secret
  from watermelon_private.push_config
  where id = 1;

  if v_secret is null or v_secret = '' then
    return new;
  end if;

  if tg_table_name = 'watermelon_requests' and tg_op = 'INSERT' then
    -- A new WhatsApp lead immediately inserts its inbound message as well.
    -- Let that message produce the single useful alert instead of two alerts.
    if coalesce(new.source, '') <> 'whatsapp' then
      v_event := 'new_request';
      v_request_id := new.id;
      v_should_send := true;
    end if;

  elsif tg_table_name = 'watermelon_messages' and tg_op = 'INSERT' then
    if new.direction = 'inbound' then
      if new.channel = 'whatsapp' and watermelon_private.mute_autovalor_push(
        new.request_id, new.phone_number_id, new.text_body, new.raw_payload
      ) then
        return new;
      end if;
      v_event := 'whatsapp_received';
      v_request_id := new.request_id;
      v_text := new.text_body;
      v_should_send := true;
    end if;

  elsif tg_table_name = 'watermelon_proposals' and tg_op = 'UPDATE' then
    if (
      old.status is distinct from new.status
      and new.status in ('accepted', 'changes_requested')
    ) or (
      old.customer_response is distinct from new.customer_response
      and nullif(trim(coalesce(new.customer_response, '')), '') is not null
    ) or (
      old.payment_status is distinct from new.payment_status
      and new.payment_status in ('paid', 'refunded')
    ) or (
      old.payment_method is distinct from new.payment_method
      and new.payment_method is not null
    ) then
      v_event := 'proposal_updated';
      v_request_id := new.request_id;
      v_detail := case
        when old.payment_method is distinct from new.payment_method
          then 'Customer selected ' || replace(new.payment_method, '_', ' ') || '.'
        when old.payment_status is distinct from new.payment_status
          then 'Payment status: ' || replace(new.payment_status, '_', ' ')
        when old.status is distinct from new.status
          then 'Proposal status: ' || replace(new.status, '_', ' ')
        else 'The customer sent an update about the proposal.'
      end;
      v_should_send := not v_is_admin;
    end if;

  elsif tg_table_name = 'watermelon_booking_requests' and tg_op = 'UPDATE' then
    if (
      old.status is distinct from new.status
      or old.payment_status is distinct from new.payment_status
      or old.payment_method is distinct from new.payment_method
    ) then
      select id into v_request_id
      from public.watermelon_requests
      where linked_booking_id = new.id
      limit 1;

      v_event := 'booking_updated';
      v_detail := case
        when old.payment_method is distinct from new.payment_method
          then 'Customer selected ' || replace(coalesce(new.payment_method,'payment method'), '_', ' ') || '.'
        else 'Booking: ' || replace(new.status, '_', ' ')
          || ' · Payment: ' || replace(new.payment_status, '_', ' ')
      end;
      v_should_send := v_request_id is not null and not v_is_admin;
    end if;
  end if;

  if v_should_send then
    perform net.http_post(
      url := 'https://bwujfaptrrkshxarzbid.supabase.co/functions/v1/watermelon-push-notify',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'x-watermelon-push-secret', v_secret
      ),
      body := jsonb_build_object(
        'event', v_event,
        'request_id', v_request_id,
        'text', v_text,
        'detail', v_detail
      )
    );
  end if;

  return new;
end;
$function$;
