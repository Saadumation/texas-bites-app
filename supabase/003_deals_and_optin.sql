-- =====================================================================
-- Texas Bites – marketing text opt-in + in-app deals
-- =====================================================================

-- ---------- Text-message consent (TCPA) ------------------------------
alter table texas_bites.customers
  add column sms_optin     boolean not null default false,
  add column sms_optin_at  timestamptz,
  add column sms_optout_at timestamptz,
  add column sms_consent   text;        -- exact wording the customer agreed to

-- Wording shown next to the checkbox; stored with each opt-in as proof of consent
alter table texas_bites.settings
  add column sms_consent_text text not null default
    'Text me deals and offers from Texas Bites. Up to 8 msgs/month. Msg & data rates may apply. Consent is not required to buy. Reply STOP to opt out, HELP for help.';

-- ---------- Deals -----------------------------------------------------
create table texas_bites.deals (
  id         bigserial primary key,
  title      text not null check (length(title) between 1 and 60),
  descr      text not null default '',
  kind       text not null check (kind in ('amount_off','percent_off','free_item','points_mult')),
  value      numeric(8,2) not null default 0 check (value >= 0),   -- $ off, % off, or points multiplier
  item_id    text references texas_bites.menu_items(id),          -- for free_item
  min_sub    numeric(8,2) not null default 0 check (min_sub >= 0),
  audience   text not null default 'all' check (audience in ('all','members','lapsed')),
  days       int[],                                                -- 0=Sun … 6=Sat; null = every day
  starts_on  date,
  ends_on    date,
  active     boolean not null default true,
  created_at timestamptz not null default now(),
  check (kind <> 'free_item' or item_id is not null),
  check (kind <> 'percent_off' or value <= 100),
  check (kind <> 'points_mult' or value between 1 and 10)
);
alter table texas_bites.deals enable row level security;

alter table texas_bites.orders
  add column discount     numeric(10,2) not null default 0,
  add column deal_title   text,
  add column points_deal  text;

-- ---------- Deal helpers ---------------------------------------------
-- Is this member "lapsed" (ordered before, but not in the last 21 days)?
create or replace function texas_bites.is_lapsed(p_phone text) returns boolean
language sql stable set search_path = '' as $$
  select p_phone is not null
     and exists (select 1 from texas_bites.orders where phone = p_phone and member and status = 'completed')
     and not exists (select 1 from texas_bites.orders where phone = p_phone and member and status <> 'cancelled'
                     and created_at > now() - interval '21 days')
$$;

-- Deals running right now (store time) that this customer may use
create or replace function texas_bites.live_deals(p_phone text) returns setof texas_bites.deals
language sql stable set search_path = '' as $$
  select d.* from texas_bites.deals d,
         lateral (select (now() at time zone 'America/Chicago') t) n
  where d.active
    and (d.starts_on is null or d.starts_on <= n.t::date)
    and (d.ends_on   is null or d.ends_on   >= n.t::date)
    and (d.days is null or cardinality(d.days) = 0 or extract(dow from n.t)::int = any(d.days))
    and (d.audience = 'all'
         or (d.audience = 'members' and p_phone is not null)
         or (d.audience = 'lapsed'  and texas_bites.is_lapsed(p_phone)))
$$;

create or replace function texas_bites.deal_json(d texas_bites.deals) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('id', d.id, 'title', d.title, 'desc', d.descr, 'kind', d.kind, 'value', d.value,
    'itemId', d.item_id, 'minSub', d.min_sub, 'audience', d.audience, 'days', to_jsonb(d.days),
    'startsOn', d.starts_on, 'endsOn', d.ends_on, 'active', d.active)
$$;

-- ---------- Profile / order JSON (add opt-in + discount) -------------
create or replace function texas_bites.profile(p_phone text) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'name', c.name, 'phone', c.phone, 'points', c.points, 'lifetime', c.lifetime, 'smsOptin', c.sms_optin,
    'pending', coalesce((select sum(earn) from texas_bites.orders o
                         where o.phone = c.phone and o.member and not o.points_awarded and o.status <> 'cancelled'), 0),
    'history', coalesce((select jsonb_agg(jsonb_build_object('t', h.created_at, 'd', h.descr, 'p', h.delta)
                                          order by h.created_at desc, h.id desc)
                         from (select * from texas_bites.points_history
                               where phone = c.phone order by created_at desc, id desc limit 30) h), '[]'::jsonb))
  from texas_bites.customers c where c.phone = p_phone
$$;

create or replace function texas_bites.order_json(o texas_bites.orders, p_staff boolean default false) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', o.id, 'num', o.num, 'track', o.track_token, 'created', o.created_at,
    'name', o.name, 'phone', case when p_staff then o.phone else right(o.phone,4) end,
    'member', o.member, 'time', o.pickup_time, 'type', o.order_type, 'pay', o.pay,
    'lines', o.lines, 'sub', o.sub, 'discount', o.discount, 'deal', o.deal_title, 'pointsDeal', o.points_deal,
    'tax', o.tax, 'total', o.total, 'earn', o.earn,
    'pointsUsed', o.points_used, 'status', o.status, 'pointsAwarded', o.points_awarded)
$$;

-- ---------- Public: menu now includes consent wording ----------------
create or replace function public.tb_menu() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'items', (select jsonb_agg(jsonb_build_object(
                'id', id, 'cat', cat, 'name', name, 'price', price, 'emoji', emoji, 'desc', descr,
                'mods', mods, 'flavor', flavor, 'tag', tag, 'popular', popular, 'soldOut', sold_out,
                'photoVer', case when photo is null then 0 else photo_ver end) order by sort)
              from texas_bites.menu_items),
    'mods', (select jsonb_object_agg(group_id, g) from (
               select group_id, jsonb_agg(jsonb_build_object('id', id, 'name', name, 'price', price, 'meal', meal) order by sort) g
               from texas_bites.mods group by group_id) x),
    'flavors', (select jsonb_agg(name order by sort) from texas_bites.flavors),
    'rewards', (select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'cost', cost, 'itemId', item_id, 'emoji', emoji) order by sort)
                from texas_bites.rewards),
    'tiers', (select jsonb_agg(jsonb_build_object('name', name, 'min', min_spend, 'mult', mult) order by min_spend)
              from texas_bites.tiers),
    'settings', (select jsonb_build_object('paused', paused, 'tax', tax_rate, 'ppd', points_per_dollar,
                                           'bonus', signup_bonus, 'smsConsent', sms_consent_text) from texas_bites.settings))
$$;

-- Deals running now. Members-only / come-back deals are listed for everyone
-- (as a reason to join) but flagged with whether this customer qualifies.
create or replace function public.tb_deals(p_token uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  with me as (select texas_bites.session_phone(p_token) phone),
       running as (
         select d.* from texas_bites.deals d,
                lateral (select (now() at time zone 'America/Chicago') t) n
         where d.active
           and (d.starts_on is null or d.starts_on <= n.t::date)
           and (d.ends_on   is null or d.ends_on   >= n.t::date)
           and (d.days is null or cardinality(d.days) = 0 or extract(dow from n.t)::int = any(d.days)))
  select coalesce(jsonb_agg(texas_bites.deal_json(r) || jsonb_build_object(
           'eligible', r.id in (select id from texas_bites.live_deals((select phone from me))))
         order by r.id), '[]'::jsonb)
  from running r
  -- hide come-back offers from people they don't apply to
  where r.audience <> 'lapsed' or r.id in (select id from texas_bites.live_deals((select phone from me)))
$$;

-- Join with optional marketing-text consent (drop old 3-arg version first)
drop function if exists public.tb_join(text, text, text);
create or replace function public.tb_join(p_name text, p_phone text, p_pin text, p_sms_optin boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.norm_phone(p_phone); v_bonus int; v_tok uuid; v_consent text;
begin
  if length(v_phone) <> 10 then raise exception 'BAD_PHONE' using hint = 'Enter a 10-digit phone number'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'BAD_NAME' using hint = 'Enter your name'; end if;
  if p_pin !~ '^\d{4}$' then raise exception 'BAD_PIN' using hint = 'PIN must be 4 digits'; end if;
  if exists (select 1 from texas_bites.customers where phone = v_phone) then
    raise exception 'EXISTS' using hint = 'That phone is already a member – sign in with your PIN';
  end if;
  select signup_bonus, sms_consent_text into v_bonus, v_consent from texas_bites.settings;
  insert into texas_bites.customers (phone, name, pin_hash, points, sms_optin, sms_optin_at, sms_consent)
    values (v_phone, left(trim(p_name),60), extensions.crypt(p_pin, extensions.gen_salt('bf')), v_bonus,
            coalesce(p_sms_optin,false),
            case when p_sms_optin then now() end,
            case when p_sms_optin then v_consent end);
  insert into texas_bites.points_history (phone, delta, descr) values (v_phone, v_bonus, 'Welcome bonus');
  insert into texas_bites.sessions (phone) values (v_phone) returning token into v_tok;
  return jsonb_build_object('token', v_tok, 'profile', texas_bites.profile(v_phone));
end $$;

-- Member turns texts on/off from their Rewards page
create or replace function public.tb_set_sms_optin(p_token uuid, p_optin boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.session_phone(p_token);
begin
  if v_phone is null then raise exception 'AUTH' using hint = 'Please sign in again'; end if;
  if p_optin then
    update texas_bites.customers set sms_optin = true, sms_optin_at = now(), sms_optout_at = null,
           sms_consent = (select sms_consent_text from texas_bites.settings)
    where phone = v_phone;
  else
    update texas_bites.customers set sms_optin = false, sms_optout_at = now() where phone = v_phone;
  end if;
  return texas_bites.profile(v_phone);
end $$;

-- ---------- Place order: apply the best deal -------------------------
create or replace function public.tb_place_order(p_token uuid, p_order jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s texas_bites.settings; v_phone text; v_member text; c texas_bites.customers;
  l jsonb; it texas_bites.menu_items; rw texas_bites.rewards; m texas_bites.mods;
  v_lines jsonb := '[]'::jsonb; v_qty int; v_unit numeric; v_modnames text[]; v_mods text[];
  v_flv text[]; v_sub numeric := 0; v_used int := 0; v_earn int := 0; v_mult numeric := 1;
  v_tax numeric; v_name text; o texas_bites.orders; v_fries_out boolean; v_is_reward boolean;
  v_disc numeric := 0; v_deal text; v_pmult numeric := 1; v_pdeal text; d texas_bites.deals; v_try numeric;
  v_paid_items jsonb := '{}'::jsonb;   -- item id -> cheapest paid unit price (for free-item deals)
begin
  select * into s from texas_bites.settings;
  if s.paused then raise exception 'PAUSED' using hint = 'Online ordering is paused right now'; end if;
  v_name  := left(trim(coalesce(p_order->>'name','')), 60);
  v_phone := texas_bites.norm_phone(p_order->>'phone');
  if v_name = '' then raise exception 'BAD_NAME' using hint = 'Enter your name'; end if;
  if length(v_phone) <> 10 then raise exception 'BAD_PHONE' using hint = 'Enter a 10-digit phone number'; end if;
  if jsonb_typeof(p_order->'lines') <> 'array' or jsonb_array_length(p_order->'lines') = 0
     or jsonb_array_length(p_order->'lines') > 40 then
    raise exception 'BAD_CART' using hint = 'Your cart is empty';
  end if;
  v_member := texas_bites.session_phone(p_token);
  if v_member is not null then
    select * into c from texas_bites.customers where phone = v_member for update;
    v_mult := (texas_bites.tier_for(c.lifetime)).mult;
  end if;
  select sold_out into v_fries_out from texas_bites.menu_items where id = 'fries';
  for l in select * from jsonb_array_elements(p_order->'lines') loop
    select * into it from texas_bites.menu_items where id = l->>'id';
    if it.id is null then raise exception 'BAD_ITEM' using hint = 'An item in your cart is no longer on the menu'; end if;
    if it.sold_out then raise exception 'SOLD_OUT' using hint = it.name || ' just sold out – please remove it'; end if;
    v_qty := greatest(1, least(50, coalesce((l->>'qty')::int, 1)));
    select coalesce(array_agg(f), '{}') into v_flv
      from jsonb_array_elements_text(coalesce(l->'flavors','[]')) f
      where f in (select name from texas_bites.flavors);
    if cardinality(v_flv) <> it.flavor then
      raise exception 'FLAVOR' using hint = 'Pick ' || it.flavor || ' flavor(s) for ' || it.name;
    end if;
    v_unit := it.price; v_modnames := '{}'; v_mods := '{}';
    for m in select * from texas_bites.mods
             where group_id = it.mods and id in (select jsonb_array_elements_text(coalesce(l->'mods','[]')))
             order by sort loop
      if m.meal and v_fries_out then raise exception 'SOLD_OUT' using hint = 'Fries are sold out – remove the meal upgrade'; end if;
      v_unit := v_unit + m.price; v_mods := v_mods || m.id; v_modnames := v_modnames || m.name;
    end loop;
    v_is_reward := coalesce(l->>'rewardId','') <> '';
    if v_is_reward then
      if v_member is null then raise exception 'AUTH' using hint = 'Sign in to Rewards to redeem'; end if;
      select * into rw from texas_bites.rewards where id = l->>'rewardId' and item_id = it.id;
      if rw.id is null then raise exception 'BAD_REWARD' using hint = 'That reward is not available'; end if;
      v_qty := 1; v_used := v_used + rw.cost;
      v_unit := v_unit - it.price;
    else
      -- remember the base price of paid items (a free-item deal covers the base item only)
      if not (v_paid_items ? it.id) then v_paid_items := v_paid_items || jsonb_build_object(it.id, it.price); end if;
    end if;
    v_sub := v_sub + v_unit * v_qty;
    v_lines := v_lines || jsonb_build_object(
      'id', it.id, 'name', it.name, 'emoji', it.emoji, 'qty', v_qty, 'unit', round(v_unit,2),
      'flavors', to_jsonb(v_flv), 'mods', to_jsonb(v_mods), 'modNames', to_jsonb(v_modnames),
      'notes', left(coalesce(l->>'notes',''), 140),
      'reward', v_is_reward, 'cost', case when v_is_reward then rw.cost else 0 end);
    rw := null;
  end loop;

  -- Deals: the single best discount, plus the best points multiplier
  for d in select * from texas_bites.live_deals(v_member) loop
    continue when v_sub < d.min_sub;
    if d.kind = 'points_mult' then
      if v_member is not null and d.value > v_pmult then v_pmult := d.value; v_pdeal := d.title; end if;
    else
      v_try := case d.kind
        when 'amount_off'  then least(d.value, v_sub)
        when 'percent_off' then round(v_sub * d.value / 100, 2)
        when 'free_item'   then coalesce((v_paid_items->>d.item_id)::numeric, 0)
      end;
      if v_try > v_disc then v_disc := v_try; v_deal := d.title; end if;
    end if;
  end loop;
  v_disc := round(least(v_disc, v_sub), 2);

  if v_used > 0 then
    if c.points < v_used then raise exception 'POINTS' using hint = 'Not enough points for the rewards in your cart'; end if;
    update texas_bites.customers set points = points - v_used where phone = v_member;
  end if;
  v_tax := round((v_sub - v_disc) * s.tax_rate, 2);
  if v_member is not null then v_earn := floor((v_sub - v_disc) * s.points_per_dollar * v_mult * v_pmult); end if;
  insert into texas_bites.orders (name, phone, member, pickup_time, order_type, pay, lines, sub, discount, deal_title,
                                  points_deal, tax, total, earn, points_used)
  values (v_name, coalesce(v_member, v_phone), v_member is not null,
          left(coalesce(p_order->>'time','ASAP'), 40),
          case when p_order->>'type' = 'Curbside' then 'Curbside' else 'Pickup' end,
          'Pay at pickup', v_lines, round(v_sub,2), v_disc, v_deal, v_pdeal, v_tax,
          round(v_sub,2) - v_disc + v_tax, v_earn, v_used)
  returning * into o;
  if v_used > 0 then
    insert into texas_bites.points_history (phone, delta, descr) values (v_member, -v_used, 'Redeemed on order #' || o.num);
  end if;
  return texas_bites.order_json(o);
end $$;

-- Lifetime spend counts what the customer actually paid (after discounts)
create or replace function public.tb_staff_set_status(p_token uuid, p_order_id bigint, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o texas_bites.orders; allowed text[];
begin
  perform texas_bites.staff_ok(p_token);
  select * into o from texas_bites.orders where id = p_order_id for update;
  if o.id is null then raise exception 'NOT_FOUND' using hint = 'Order not found'; end if;
  allowed := case o.status
    when 'received'  then array['preparing','cancelled']
    when 'preparing' then array['ready','cancelled']
    when 'ready'     then array['completed','cancelled']
    else '{}'::text[] end;
  if not p_status = any(allowed) then
    raise exception 'BAD_STATUS' using hint = 'Order #' || o.num || ' is already ' || o.status;
  end if;
  update texas_bites.orders set status = p_status, updated_at = now() where id = o.id returning * into o;
  if p_status = 'completed' and o.member and not o.points_awarded then
    update texas_bites.customers set points = points + o.earn, lifetime = lifetime + (o.sub - o.discount) where phone = o.phone;
    insert into texas_bites.points_history (phone, delta, descr)
      values (o.phone, o.earn, 'Order #' || o.num || coalesce(' · ' || o.points_deal, ''));
    update texas_bites.orders set points_awarded = true where id = o.id returning * into o;
  elsif p_status = 'cancelled' and o.member and o.points_used > 0 then
    update texas_bites.customers set points = points + o.points_used where phone = o.phone;
    insert into texas_bites.points_history (phone, delta, descr)
      values (o.phone, o.points_used, 'Refund – order #' || o.num || ' cancelled');
  end if;
  return texas_bites.order_json(o, true);
end $$;

-- ---------- Staff: deals manager & opt-in list ------------------------
create or replace function public.tb_staff_deals(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  return coalesce((select jsonb_agg(texas_bites.deal_json(d) order by d.active desc, d.id desc)
                   from texas_bites.deals d), '[]'::jsonb);
end $$;

create or replace function public.tb_staff_save_deal(p_token uuid, p_deal jsonb) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_id bigint := nullif(p_deal->>'id','')::bigint; v_days int[];
begin
  perform texas_bites.staff_ok(p_token);
  -- friendly validation (the table constraints are the final safety net)
  if coalesce(trim(p_deal->>'title'),'') = '' then raise exception 'BAD_DEAL' using hint = 'Give the deal a title'; end if;
  if coalesce(p_deal->>'kind','') not in ('amount_off','percent_off','free_item','points_mult') then
    raise exception 'BAD_DEAL' using hint = 'Pick a deal type'; end if;
  if p_deal->>'kind' = 'percent_off' and coalesce((p_deal->>'value')::numeric,0) not between 1 and 100 then
    raise exception 'BAD_DEAL' using hint = 'Percent off must be 1–100'; end if;
  if p_deal->>'kind' = 'amount_off' and coalesce((p_deal->>'value')::numeric,0) <= 0 then
    raise exception 'BAD_DEAL' using hint = 'Enter how many dollars off'; end if;
  if p_deal->>'kind' = 'points_mult' and coalesce((p_deal->>'value')::numeric,0) not between 1.1 and 10 then
    raise exception 'BAD_DEAL' using hint = 'Points multiplier must be between 1.1 and 10'; end if;
  if p_deal->>'kind' = 'free_item' and not exists (select 1 from texas_bites.menu_items where id = p_deal->>'itemId') then
    raise exception 'BAD_DEAL' using hint = 'Pick the free item'; end if;
  if nullif(p_deal->>'startsOn','')::date > nullif(p_deal->>'endsOn','')::date then
    raise exception 'BAD_DEAL' using hint = 'End date is before start date'; end if;
  if exists (select 1 from jsonb_array_elements_text(coalesce(p_deal->'days','[]')) x where x !~ '^[0-6]$') then
    raise exception 'BAD_DEAL' using hint = 'Invalid day of week'; end if;
  select array_agg(x::int order by x::int) into v_days
    from jsonb_array_elements_text(coalesce(p_deal->'days','[]')) x;
  if v_id is null then
    insert into texas_bites.deals (title, descr, kind, value, item_id, min_sub, audience, days, starts_on, ends_on, active)
    values (trim(p_deal->>'title'), coalesce(p_deal->>'desc',''), p_deal->>'kind', coalesce((p_deal->>'value')::numeric,0),
            nullif(p_deal->>'itemId',''), coalesce((p_deal->>'minSub')::numeric,0), coalesce(p_deal->>'audience','all'),
            v_days, nullif(p_deal->>'startsOn','')::date, nullif(p_deal->>'endsOn','')::date,
            coalesce((p_deal->>'active')::boolean, true))
    returning id into v_id;
  else
    update texas_bites.deals set title = trim(p_deal->>'title'), descr = coalesce(p_deal->>'desc',''),
      kind = p_deal->>'kind', value = coalesce((p_deal->>'value')::numeric,0), item_id = nullif(p_deal->>'itemId',''),
      min_sub = coalesce((p_deal->>'minSub')::numeric,0), audience = coalesce(p_deal->>'audience','all'), days = v_days,
      starts_on = nullif(p_deal->>'startsOn','')::date, ends_on = nullif(p_deal->>'endsOn','')::date,
      active = coalesce((p_deal->>'active')::boolean, true)
    where id = v_id;
  end if;
  update texas_bites.settings set updated_at = now();   -- tells open apps to refresh
  return v_id;
end $$;

create or replace function public.tb_staff_delete_deal(p_token uuid, p_id bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  delete from texas_bites.deals where id = p_id;
  update texas_bites.settings set updated_at = now();
end $$;

-- Members who agreed to marketing texts (for upload to a texting service)
create or replace function public.tb_staff_sms_list(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('name', name, 'phone', phone, 'optinAt', sms_optin_at,
                                                       'consent', sms_consent) order by sms_optin_at)
                   from texas_bites.customers where sms_optin), '[]'::jsonb);
end $$;

-- Dashboard: add opt-in count
create or replace function public.tb_staff_dashboard(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_day timestamptz := date_trunc('day', now() at time zone 'America/Chicago') at time zone 'America/Chicago';
begin
  perform texas_bites.staff_ok(p_token);
  return jsonb_build_object(
    'open', coalesce((select jsonb_agg(texas_bites.order_json(o, true) order by o.created_at)
                      from texas_bites.orders o where status in ('received','preparing','ready')), '[]'),
    'closed', coalesce((select jsonb_agg(x.j order by x.u desc) from (
                         select texas_bites.order_json(o, true) j, o.updated_at u from texas_bites.orders o
                         where status in ('completed','cancelled') order by updated_at desc limit 10) x), '[]'),
    'todayCount', (select count(*) from texas_bites.orders where created_at >= v_day and status <> 'cancelled'),
    'todaySales', (select coalesce(sum(total),0) from texas_bites.orders where created_at >= v_day and status <> 'cancelled'),
    'memberCount', (select count(*) from texas_bites.customers),
    'optinCount', (select count(*) from texas_bites.customers where sms_optin),
    'members', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'phone', phone, 'points', points,
                                'lifetime', lifetime, 'sms', sms_optin, 'tier', (texas_bites.tier_for(lifetime)).name) order by lifetime desc)
                         from (select * from texas_bites.customers order by lifetime desc limit 50) c), '[]'),
    'lastOrderId', (select max(id) from texas_bites.orders));
end $$;

-- ---------- Permissions ----------------------------------------------
revoke all on all functions in schema texas_bites from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'tb\_%' loop
    execute format('revoke all on function %s from public', f.sig);
    execute format('grant execute on function %s to anon, authenticated', f.sig);
  end loop;
end $$;
