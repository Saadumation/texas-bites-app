-- =====================================================================
-- Texas Bites – business hours + spam/abuse limits
-- All times are store-local (America/Chicago).
-- =====================================================================

-- ---------- Hours, closed dates, limits ------------------------------
create table texas_bites.hours (
  dow      int primary key check (dow between 0 and 6),      -- 0 = Sunday
  open_at  time not null default '19:00',
  close_at time not null default '00:00',                    -- earlier than open_at = closes after midnight
  closed   boolean not null default false
);
insert into texas_bites.hours (dow) select g from generate_series(0,6) g on conflict do nothing;

create table texas_bites.closures (
  day    date primary key,
  reason text not null default ''
);

create table texas_bites.blocked_phones (
  phone      text primary key check (phone ~ '^\d{10}$'),
  reason     text not null default '',
  created_at timestamptz not null default now()
);

alter table texas_bites.settings
  add column order_cutoff_min        int not null default 15  check (order_cutoff_min between 0 and 120),
  add column prep_min                int not null default 20  check (prep_min between 5 and 120),
  add column max_open_per_phone      int not null default 3   check (max_open_per_phone between 1 and 20),
  add column max_orders_per_hour     int not null default 5   check (max_orders_per_hour between 1 and 50),
  add column max_orders_per_ip_10min int not null default 6   check (max_orders_per_ip_10min between 1 and 100),
  add column max_joins_per_ip_hour   int not null default 5   check (max_joins_per_ip_hour between 1 and 100),
  add column max_unpaid_total        numeric(8,2) not null default 150 check (max_unpaid_total between 10 and 5000);

alter table texas_bites.orders    add column pickup_at timestamp, add column ip_hash text;   -- pickup_at is store-local
alter table texas_bites.customers add column ip_hash text;
create index on texas_bites.orders (ip_hash, created_at);
create index on texas_bites.customers (ip_hash, created_at);

alter table texas_bites.hours          enable row level security;
alter table texas_bites.closures       enable row level security;
alter table texas_bites.blocked_phones enable row level security;

-- ---------- Time helpers ---------------------------------------------
create or replace function texas_bites.local_now() returns timestamp
language sql stable set search_path = '' as $$
  select (now() at time zone 'America/Chicago')
$$;

-- Opening windows for store days today+d0 .. today+d1 (closed days and closed dates skipped)
create or replace function texas_bites.windows(d0 int, d1 int)
returns table (s timestamp, e timestamp)
language sql stable set search_path = '' as $$
  select (x.d + h.open_at)::timestamp,
         (x.d + h.close_at)::timestamp + case when h.close_at <= h.open_at then interval '1 day' else interval '0' end
  from (select (texas_bites.local_now()::date + g) d from generate_series(d0, d1) g) x
  join texas_bites.hours h on h.dow = extract(dow from x.d)::int
  where not h.closed
    and not exists (select 1 from texas_bites.closures c where c.day = x.d)
  order by 1
$$;

-- Hashed client IP (from the API gateway headers); null when unknown
create or replace function texas_bites.client_ip_hash() returns text
language sql stable set search_path = '' as $$
  select case when ip is null or ip = '' then null else md5('tb:' || ip) end
  from (select coalesce(h->>'cf-connecting-ip', trim(split_part(h->>'x-forwarded-for', ',', 1)), h->>'x-real-ip') ip
        from (select nullif(current_setting('request.headers', true), '')::json h) a) b
$$;

-- What can a customer do right now? ASAP? which pickup slots? when do we next open?
create or replace function texas_bites.store_status() returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  st texas_bites.settings; n timestamp := texas_bites.local_now();
  cut interval; prep interval; cur_e timestamp; slots jsonb; nxt timestamp; msg text;
begin
  select * into st from texas_bites.settings;
  cut := make_interval(mins => st.order_cutoff_min); prep := make_interval(mins => st.prep_min);

  -- open for ASAP orders right now?
  select w.e into cur_e from texas_bites.windows(-1, 0) w where w.s <= n and n < w.e - cut order by w.e limit 1;

  -- pickup slots for the rest of this opening (and later today), every 15 minutes
  select coalesce(jsonb_agg(jsonb_build_object('at', to_char(t, 'YYYY-MM-DD HH24:MI'), 'label', to_char(t, 'FMHH12:MI AM')) order by t), '[]')
    into slots
  from (select distinct t from texas_bites.windows(-1, 0) w,
          generate_series(date_trunc('hour', greatest(w.s, n + prep)), w.e - cut, interval '15 minutes') t
        where t >= greatest(w.s, n + prep) and t <= w.e - cut and t < n + interval '18 hours'
        order by t limit 48) x;

  select min(w.s) into nxt from texas_bites.windows(-1, 8) w where w.s > n;

  msg := case
    when st.paused then 'Online ordering is paused right now — the kitchen is catching up.'
    when cur_e is not null then null
    when jsonb_array_length(slots) > 0 then 'We open at ' || to_char((slots->0->>'at')::timestamp, 'FMHH12:MI AM') || ' — order ahead for pickup.'
    when nxt is not null then 'We''re closed right now. We open ' ||
         case when nxt::date = n::date then 'today'
              when nxt::date = n::date + 1 then 'tomorrow'
              else to_char(nxt, 'FMDay') end || ' at ' || to_char(nxt, 'FMHH12:MI AM') || '.'
    else 'We''re closed right now.' end;

  return jsonb_build_object(
    'asap', cur_e is not null and not st.paused,
    'slots', case when st.paused then '[]'::jsonb else slots end,
    'lastOrder', case when cur_e is not null then to_char(cur_e - cut, 'FMHH12:MI AM') end,
    'prepMin', st.prep_min,
    'message', msg,
    'week', (select jsonb_agg(jsonb_build_object('dow', dow, 'open', to_char(open_at,'HH24:MI'), 'close', to_char(close_at,'HH24:MI'), 'closed', closed) order by dow)
             from texas_bites.hours));
end $$;

create or replace function public.tb_store_status() returns jsonb
language sql stable security definer set search_path = '' as $$
  select texas_bites.store_status()
$$;

-- ---------- Order JSON: include pickup time ---------------------------
create or replace function texas_bites.order_json(o texas_bites.orders, p_staff boolean default false) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', o.id, 'num', o.num, 'track', o.track_token, 'created', o.created_at,
    'name', o.name, 'phone', case when p_staff then o.phone else right(o.phone,4) end,
    'member', o.member, 'time', o.pickup_time, 'pickupAt', to_char(o.pickup_at, 'YYYY-MM-DD HH24:MI'),
    'type', o.order_type, 'pay', o.pay,
    'lines', o.lines, 'sub', o.sub, 'discount', o.discount, 'deal', o.deal_title, 'pointsDeal', o.points_deal,
    'tax', o.tax, 'total', o.total, 'earn', o.earn,
    'pointsUsed', o.points_used, 'status', o.status, 'pointsAwarded', o.points_awarded)
$$;

-- ---------- Join: limit sign-ups per device ---------------------------
create or replace function public.tb_join(p_name text, p_phone text, p_pin text, p_sms_optin boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.norm_phone(p_phone); v_bonus int; v_tok uuid; v_consent text; v_ip text := texas_bites.client_ip_hash(); v_max int;
begin
  if length(v_phone) <> 10 then raise exception 'BAD_PHONE' using hint = 'Enter a 10-digit phone number'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'BAD_NAME' using hint = 'Enter your name'; end if;
  if p_pin !~ '^\d{4}$' then raise exception 'BAD_PIN' using hint = 'PIN must be 4 digits'; end if;
  if exists (select 1 from texas_bites.customers where phone = v_phone) then
    raise exception 'EXISTS' using hint = 'That phone is already a member – sign in with your PIN';
  end if;
  select signup_bonus, sms_consent_text, max_joins_per_ip_hour into v_bonus, v_consent, v_max from texas_bites.settings;
  if v_ip is not null and (select count(*) from texas_bites.customers
                           where ip_hash = v_ip and created_at > now() - interval '1 hour') >= v_max then
    raise exception 'LIMIT' using hint = 'Too many sign-ups from this device – please try again later';
  end if;
  insert into texas_bites.customers (phone, name, pin_hash, points, sms_optin, sms_optin_at, sms_consent, ip_hash)
    values (v_phone, left(trim(p_name),60), extensions.crypt(p_pin, extensions.gen_salt('bf')), v_bonus,
            coalesce(p_sms_optin,false),
            case when p_sms_optin then now() end,
            case when p_sms_optin then v_consent end, v_ip);
  insert into texas_bites.points_history (phone, delta, descr) values (v_phone, v_bonus, 'Welcome bonus');
  insert into texas_bites.sessions (phone) values (v_phone) returning token into v_tok;
  return jsonb_build_object('token', v_tok, 'profile', texas_bites.profile(v_phone));
end $$;

-- ---------- Place order: hours, pickup time, abuse limits -------------
-- p_order: {name, phone, pickupAt ('YYYY-MM-DD HH24:MI' store-local, or empty for ASAP), type, lines:[…]}
create or replace function public.tb_place_order(p_token uuid, p_order jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s texas_bites.settings; v_phone text; v_member text; c texas_bites.customers;
  l jsonb; it texas_bites.menu_items; rw texas_bites.rewards; m texas_bites.mods;
  v_lines jsonb := '[]'::jsonb; v_qty int; v_unit numeric; v_modnames text[]; v_mods text[];
  v_flv text[]; v_sub numeric := 0; v_used int := 0; v_earn int := 0; v_mult numeric := 1;
  v_tax numeric; v_name text; o texas_bites.orders; v_fries_out boolean; v_is_reward boolean;
  v_disc numeric := 0; v_deal text; v_pmult numeric := 1; v_pdeal text; d texas_bites.deals; v_try numeric;
  v_paid_items jsonb := '{}'::jsonb;
  v_now timestamp := texas_bites.local_now(); v_pick_txt text; v_pickup_at timestamp; v_label text;
  v_key text; v_ip text := texas_bites.client_ip_hash(); v_items int := 0;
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
  v_key := coalesce(v_member, v_phone);

  -- blocked numbers (checked against both the typed phone and the member phone)
  if exists (select 1 from texas_bites.blocked_phones where phone in (v_phone, v_key)) then
    raise exception 'BLOCKED' using hint = 'We couldn''t place this order online. Please call the store.';
  end if;

  -- business hours / pickup time
  v_pick_txt := nullif(trim(coalesce(p_order->>'pickupAt','')), '');
  if v_pick_txt is null then
    if not exists (select 1 from texas_bites.windows(-1, 0) w
                   where w.s <= v_now and v_now < w.e - make_interval(mins => s.order_cutoff_min)) then
      raise exception 'CLOSED' using hint = coalesce(texas_bites.store_status()->>'message', 'We''re closed right now') ||
        case when jsonb_array_length(texas_bites.store_status()->'slots') > 0 then ' Please choose a pickup time.' else '' end;
    end if;
    v_label := 'ASAP (~' || s.prep_min || ' min)';
  else
    begin v_pickup_at := to_timestamp(v_pick_txt, 'YYYY-MM-DD HH24:MI')::timestamp;
    exception when others then raise exception 'BAD_TIME' using hint = 'Please choose a pickup time'; end;
    if v_pickup_at < v_now + make_interval(mins => s.prep_min) - interval '5 minutes'
       or v_pickup_at > v_now + interval '18 hours'
       or not exists (select 1 from texas_bites.windows(-1, 0) w
                      where w.s <= v_pickup_at and v_pickup_at <= w.e - make_interval(mins => s.order_cutoff_min)) then
      raise exception 'BAD_TIME' using hint = 'That pickup time is no longer available – please choose another';
    end if;
    v_label := to_char(v_pickup_at, 'FMHH12:MI AM');
  end if;

  -- abuse limits
  if (select count(*) from texas_bites.orders where phone = v_key and status in ('received','preparing','ready')) >= s.max_open_per_phone then
    raise exception 'LIMIT' using hint = 'You already have ' || s.max_open_per_phone || ' orders in progress. Please wait until one is picked up, or call the store.';
  end if;
  if (select count(*) from texas_bites.orders where phone = v_key and created_at > now() - interval '1 hour') >= s.max_orders_per_hour then
    raise exception 'LIMIT' using hint = 'Too many orders from this phone number in the last hour – please call the store.';
  end if;
  if v_ip is not null and (select count(*) from texas_bites.orders where ip_hash = v_ip and created_at > now() - interval '10 minutes') >= s.max_orders_per_ip_10min then
    raise exception 'LIMIT' using hint = 'Too many orders from this device – please try again in a few minutes.';
  end if;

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
      if not (v_paid_items ? it.id) then v_paid_items := v_paid_items || jsonb_build_object(it.id, it.price); end if;
    end if;
    v_items := v_items + v_qty;
    v_sub := v_sub + v_unit * v_qty;
    v_lines := v_lines || jsonb_build_object(
      'id', it.id, 'name', it.name, 'emoji', it.emoji, 'qty', v_qty, 'unit', round(v_unit,2),
      'flavors', to_jsonb(v_flv), 'mods', to_jsonb(v_mods), 'modNames', to_jsonb(v_modnames),
      'notes', left(coalesce(l->>'notes',''), 140),
      'reward', v_is_reward, 'cost', case when v_is_reward then rw.cost else 0 end);
    rw := null;
  end loop;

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
  v_tax := round((v_sub - v_disc) * s.tax_rate, 2);

  -- big pay-at-pickup orders are the classic prank: cap them
  if round(v_sub,2) - v_disc + v_tax > s.max_unpaid_total then
    raise exception 'LIMIT' using hint = 'Online pay-at-pickup orders are limited to $' || trim(to_char(s.max_unpaid_total, 'FM999990.00')) ||
      '. For bigger orders please call the store.';
  end if;

  if v_used > 0 then
    if c.points < v_used then raise exception 'POINTS' using hint = 'Not enough points for the rewards in your cart'; end if;
    update texas_bites.customers set points = points - v_used where phone = v_member;
  end if;
  if v_member is not null then v_earn := floor((v_sub - v_disc) * s.points_per_dollar * v_mult * v_pmult); end if;
  insert into texas_bites.orders (name, phone, member, pickup_time, pickup_at, order_type, pay, lines, sub, discount, deal_title,
                                  points_deal, tax, total, earn, points_used, ip_hash)
  values (v_name, v_key, v_member is not null, v_label, v_pickup_at,
          case when p_order->>'type' = 'Curbside' then 'Curbside' else 'Pickup' end,
          'Pay at pickup', v_lines, round(v_sub,2), v_disc, v_deal, v_pdeal, v_tax,
          round(v_sub,2) - v_disc + v_tax, v_earn, v_used, v_ip)
  returning * into o;
  if v_used > 0 then
    insert into texas_bites.points_history (phone, delta, descr) values (v_member, -v_used, 'Redeemed on order #' || o.num);
  end if;
  return texas_bites.order_json(o);
end $$;

-- ---------- Staff: hours, closed dates, limits, blocking -------------
create or replace function public.tb_staff_settings(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  return jsonb_build_object(
    'hours', (select jsonb_agg(jsonb_build_object('dow', dow, 'open', to_char(open_at,'HH24:MI'), 'close', to_char(close_at,'HH24:MI'), 'closed', closed) order by dow) from texas_bites.hours),
    'closures', coalesce((select jsonb_agg(jsonb_build_object('day', day, 'reason', reason) order by day)
                          from texas_bites.closures where day >= texas_bites.local_now()::date), '[]'),
    'limits', (select jsonb_build_object('cutoff', order_cutoff_min, 'prep', prep_min, 'maxOpen', max_open_per_phone,
                 'maxHour', max_orders_per_hour, 'maxIp', max_orders_per_ip_10min, 'maxJoins', max_joins_per_ip_hour,
                 'maxTotal', max_unpaid_total) from texas_bites.settings),
    'blocked', coalesce((select jsonb_agg(jsonb_build_object('phone', phone, 'reason', reason, 'at', created_at) order by created_at desc)
                         from texas_bites.blocked_phones), '[]'));
end $$;

create or replace function public.tb_staff_save_hours(p_token uuid, p_hours jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare h jsonb;
begin
  perform texas_bites.staff_ok(p_token);
  if jsonb_typeof(p_hours) <> 'array' then raise exception 'BAD_HOURS' using hint = 'Hours missing'; end if;
  for h in select * from jsonb_array_elements(p_hours) loop
    if (h->>'dow') !~ '^[0-6]$' or (h->>'open') !~ '^\d{2}:\d{2}$' or (h->>'close') !~ '^\d{2}:\d{2}$' then
      raise exception 'BAD_HOURS' using hint = 'Use times like 11:00 and 21:00';
    end if;
    if not coalesce((h->>'closed')::boolean, false) and (h->>'open') = (h->>'close') then
      raise exception 'BAD_HOURS' using hint = 'Opening and closing time can''t be the same';
    end if;
    update texas_bites.hours set open_at = (h->>'open')::time, close_at = (h->>'close')::time,
           closed = coalesce((h->>'closed')::boolean, false)
    where dow = (h->>'dow')::int;
  end loop;
  update texas_bites.settings set updated_at = now();
end $$;

create or replace function public.tb_staff_set_closure(p_token uuid, p_day date, p_reason text, p_closed boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  if p_day is null then raise exception 'BAD_DATE' using hint = 'Pick a date'; end if;
  if p_closed then
    insert into texas_bites.closures (day, reason) values (p_day, left(coalesce(p_reason,''), 60))
      on conflict (day) do update set reason = excluded.reason;
  else
    delete from texas_bites.closures where day = p_day;
  end if;
  update texas_bites.settings set updated_at = now();
end $$;

create or replace function public.tb_staff_save_limits(p_token uuid, p jsonb) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  begin
    update texas_bites.settings set
      order_cutoff_min        = (p->>'cutoff')::int,
      prep_min                = (p->>'prep')::int,
      max_open_per_phone      = (p->>'maxOpen')::int,
      max_orders_per_hour     = (p->>'maxHour')::int,
      max_orders_per_ip_10min = (p->>'maxIp')::int,
      max_joins_per_ip_hour   = (p->>'maxJoins')::int,
      max_unpaid_total        = (p->>'maxTotal')::numeric,
      updated_at = now();
  exception when check_violation or invalid_text_representation or not_null_violation then
    raise exception 'BAD_LIMITS' using hint = 'One of the numbers is out of range – check the limits and try again';
  end;
end $$;

create or replace function public.tb_staff_block(p_token uuid, p_phone text, p_reason text, p_blocked boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.norm_phone(p_phone);
begin
  perform texas_bites.staff_ok(p_token);
  if length(v_phone) <> 10 then raise exception 'BAD_PHONE' using hint = 'Enter a 10-digit phone number'; end if;
  if p_blocked then
    insert into texas_bites.blocked_phones (phone, reason) values (v_phone, left(coalesce(p_reason,''), 80))
      on conflict (phone) do update set reason = excluded.reason;
  else
    delete from texas_bites.blocked_phones where phone = v_phone;
  end if;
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
