-- =====================================================================
-- Texas Bites – ordering + loyalty backend
-- All data lives in the private schema `texas_bites` (not exposed to the
-- API). The app talks only to the tb_* functions in `public`, which run
-- with definer rights and validate everything server-side: prices,
-- sold-out items, points balances, PINs.
-- =====================================================================

create schema if not exists texas_bites;
revoke all on schema texas_bites from public, anon, authenticated;

-- ---------- Menu ------------------------------------------------------
create table texas_bites.menu_items (
  id        text primary key,
  cat       text not null,
  name      text not null,
  price     numeric(8,2) not null check (price >= 0),
  emoji     text not null default '🍽️',
  descr     text not null default '',
  mods      text,                         -- option group id
  flavor    int  not null default 0,      -- number of flavors to pick
  tag       text,
  popular   boolean not null default false,
  sort      int not null default 0,
  sold_out  boolean not null default false,
  photo     text,                         -- data: URL (resized JPEG) or https URL
  photo_ver int not null default 0
);

create table texas_bites.mods (
  group_id text not null,
  id       text not null,
  name     text not null,
  price    numeric(8,2) not null default 0 check (price >= 0),
  meal     boolean not null default false,  -- "make it a meal" (needs fries)
  sort     int not null default 0,
  primary key (group_id, id)
);

create table texas_bites.flavors (name text primary key, sort int not null default 0);

create table texas_bites.rewards (
  id text primary key, name text not null, cost int not null check (cost > 0),
  item_id text not null references texas_bites.menu_items(id), emoji text, sort int default 0
);

create table texas_bites.tiers (name text primary key, min_spend numeric(10,2) not null, mult numeric(4,2) not null);

create table texas_bites.settings (
  id int primary key default 1 check (id = 1),
  paused boolean not null default false,
  tax_rate numeric(6,4) not null default 0.0825,
  points_per_dollar int not null default 10,
  signup_bonus int not null default 100,
  staff_pin_hash text not null,
  updated_at timestamptz not null default now()
);

-- ---------- Customers & loyalty --------------------------------------
create table texas_bites.customers (
  phone      text primary key check (phone ~ '^\d{10}$'),
  name       text not null check (length(name) between 1 and 60),
  pin_hash   text not null,
  points     int not null default 0 check (points >= 0),
  lifetime   numeric(10,2) not null default 0,
  created_at timestamptz not null default now()
);

create table texas_bites.points_history (
  id bigserial primary key,
  phone text not null references texas_bites.customers(phone) on delete cascade,
  delta int not null,
  descr text not null,
  created_at timestamptz not null default now()
);
create index on texas_bites.points_history (phone, created_at desc);

create table texas_bites.sessions (
  token uuid primary key default gen_random_uuid(),
  phone text not null references texas_bites.customers(phone) on delete cascade,
  created_at timestamptz not null default now()
);

create table texas_bites.staff_sessions (
  token uuid primary key default gen_random_uuid(),
  expires_at timestamptz not null default now() + interval '14 hours'
);

-- Failed PIN attempts (simple brute-force protection)
create table texas_bites.pin_failures (
  id bigserial primary key, scope text not null, at timestamptz not null default now()
);
create index on texas_bites.pin_failures (scope, at);

-- ---------- Orders ----------------------------------------------------
create sequence texas_bites.order_num start 101;

create table texas_bites.orders (
  id            bigserial primary key,
  num           int not null default nextval('texas_bites.order_num'),
  track_token   uuid not null default gen_random_uuid(),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  name          text not null,
  phone         text not null,
  member        boolean not null default false,
  pickup_time   text not null,
  order_type    text not null,
  pay           text not null,
  lines         jsonb not null,
  sub           numeric(10,2) not null,
  tax           numeric(10,2) not null,
  total         numeric(10,2) not null,
  earn          int not null default 0,
  points_used   int not null default 0,
  status        text not null default 'received'
                check (status in ('received','preparing','ready','completed','cancelled')),
  points_awarded boolean not null default false
);
create index on texas_bites.orders (status, created_at desc);
create index on texas_bites.orders (phone, created_at desc);
create index on texas_bites.orders (track_token);

-- RLS on as a second line of defence (no policies = no direct access)
alter table texas_bites.menu_items     enable row level security;
alter table texas_bites.mods           enable row level security;
alter table texas_bites.flavors        enable row level security;
alter table texas_bites.rewards        enable row level security;
alter table texas_bites.tiers          enable row level security;
alter table texas_bites.settings       enable row level security;
alter table texas_bites.customers      enable row level security;
alter table texas_bites.points_history enable row level security;
alter table texas_bites.sessions       enable row level security;
alter table texas_bites.staff_sessions enable row level security;
alter table texas_bites.pin_failures   enable row level security;
alter table texas_bites.orders         enable row level security;

-- =====================================================================
-- Internal helpers
-- =====================================================================
create or replace function texas_bites.norm_phone(p text) returns text
language sql immutable set search_path = '' as $$
  select right(regexp_replace(coalesce(p,''), '\D', '', 'g'), 10)
$$;

create or replace function texas_bites.too_many_failures(p_scope text) returns boolean
language sql stable set search_path = '' as $$
  select count(*) >= 8 from texas_bites.pin_failures
  where scope = p_scope and at > now() - interval '15 minutes'
$$;

create or replace function texas_bites.staff_ok(p_token uuid) returns void
language plpgsql stable set search_path = '' as $$
begin
  if p_token is null or not exists (select 1 from texas_bites.staff_sessions
       where token = p_token and expires_at > now()) then
    raise exception 'STAFF_AUTH' using hint = 'Staff session expired – unlock again';
  end if;
end $$;

create or replace function texas_bites.session_phone(p_token uuid) returns text
language sql stable set search_path = '' as $$
  select phone from texas_bites.sessions where token = p_token
$$;

create or replace function texas_bites.tier_for(p_lifetime numeric) returns texas_bites.tiers
language sql stable set search_path = '' as $$
  select * from texas_bites.tiers where min_spend <= coalesce(p_lifetime,0)
  order by min_spend desc limit 1
$$;

create or replace function texas_bites.profile(p_phone text) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'name', c.name, 'phone', c.phone, 'points', c.points, 'lifetime', c.lifetime,
    'pending', coalesce((select sum(earn) from texas_bites.orders o
                         where o.phone = c.phone and o.member and not o.points_awarded
                           and o.status <> 'cancelled'), 0),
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
    'lines', o.lines, 'sub', o.sub, 'tax', o.tax, 'total', o.total, 'earn', o.earn,
    'pointsUsed', o.points_used, 'status', o.status, 'pointsAwarded', o.points_awarded)
$$;

-- =====================================================================
-- Public API (called by the app)
-- =====================================================================

-- Menu, options, rewards, settings. Photos are fetched separately.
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
                                           'bonus', signup_bonus) from texas_bites.settings))
$$;

create or replace function public.tb_photos(p_ids text[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(id, jsonb_build_object('ver', photo_ver, 'src', photo)), '{}'::jsonb)
  from texas_bites.menu_items where id = any(p_ids) and photo is not null
$$;

-- Join rewards (phone + 4-digit PIN). Returns a session token.
create or replace function public.tb_join(p_name text, p_phone text, p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.norm_phone(p_phone); v_bonus int; v_tok uuid;
begin
  if length(v_phone) <> 10 then raise exception 'BAD_PHONE' using hint = 'Enter a 10-digit phone number'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'BAD_NAME' using hint = 'Enter your name'; end if;
  if p_pin !~ '^\d{4}$' then raise exception 'BAD_PIN' using hint = 'PIN must be 4 digits'; end if;
  if exists (select 1 from texas_bites.customers where phone = v_phone) then
    raise exception 'EXISTS' using hint = 'That phone is already a member – sign in with your PIN';
  end if;
  select signup_bonus into v_bonus from texas_bites.settings;
  insert into texas_bites.customers (phone, name, pin_hash, points)
    values (v_phone, left(trim(p_name),60), extensions.crypt(p_pin, extensions.gen_salt('bf')), v_bonus);
  insert into texas_bites.points_history (phone, delta, descr) values (v_phone, v_bonus, 'Welcome bonus');
  insert into texas_bites.sessions (phone) values (v_phone) returning token into v_tok;
  return jsonb_build_object('token', v_tok, 'profile', texas_bites.profile(v_phone));
end $$;

create or replace function public.tb_login(p_phone text, p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_phone text := texas_bites.norm_phone(p_phone); v_hash text; v_tok uuid;
begin
  -- errors are returned (not raised) so the failed-attempt record is kept
  if texas_bites.too_many_failures('c:'||v_phone) then
    return jsonb_build_object('error', 'Too many tries – wait 15 minutes');
  end if;
  select pin_hash into v_hash from texas_bites.customers where phone = v_phone;
  if v_hash is null then return jsonb_build_object('error', 'No member with that phone – join instead', 'code', 'NOT_FOUND'); end if;
  if extensions.crypt(coalesce(p_pin,''), v_hash) <> v_hash then
    insert into texas_bites.pin_failures (scope) values ('c:'||v_phone);
    return jsonb_build_object('error', 'Wrong PIN');
  end if;
  insert into texas_bites.sessions (phone) values (v_phone) returning token into v_tok;
  return jsonb_build_object('token', v_tok, 'profile', texas_bites.profile(v_phone));
end $$;

create or replace function public.tb_logout(p_token uuid) returns void
language sql security definer set search_path = '' as $$
  delete from texas_bites.sessions where token = p_token
$$;

create or replace function public.tb_me(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_phone text := texas_bites.session_phone(p_token);
begin
  if v_phone is null then return null; end if;
  return texas_bites.profile(v_phone);
end $$;

-- Orders visible to this customer: member session and/or guest tracking tokens
create or replace function public.tb_my_orders(p_token uuid, p_tracks uuid[]) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(texas_bites.order_json(o) order by o.created_at desc), '[]'::jsonb)
  from (select * from texas_bites.orders o
        where (o.phone = texas_bites.session_phone(p_token) and o.created_at > now() - interval '120 days')
           or o.track_token = any(coalesce(p_tracks, '{}'))
        order by o.created_at desc limit 30) o
$$;

-- Place an order. Server recomputes every price; client prices are ignored.
-- p_order: {name, phone, time, type, lines:[{id,qty,flavors[],mods[],notes,rewardId}]}
create or replace function public.tb_place_order(p_token uuid, p_order jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s texas_bites.settings; v_phone text; v_member text; c texas_bites.customers;
  l jsonb; it texas_bites.menu_items; rw texas_bites.rewards; m texas_bites.mods;
  v_lines jsonb := '[]'::jsonb; v_qty int; v_unit numeric; v_modnames text[]; v_mods text[];
  v_flv text[]; v_sub numeric := 0; v_used int := 0; v_earn int := 0; v_mult numeric := 1;
  v_tax numeric; v_name text; o texas_bites.orders; v_fries_out boolean; v_is_reward boolean;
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

    -- flavors
    select coalesce(array_agg(f), '{}') into v_flv
      from jsonb_array_elements_text(coalesce(l->'flavors','[]')) f
      where f in (select name from texas_bites.flavors);
    if cardinality(v_flv) <> it.flavor then
      raise exception 'FLAVOR' using hint = 'Pick ' || it.flavor || ' flavor(s) for ' || it.name;
    end if;

    -- options
    v_unit := it.price; v_modnames := '{}'; v_mods := '{}';
    for m in select * from texas_bites.mods
             where group_id = it.mods
               and id in (select jsonb_array_elements_text(coalesce(l->'mods','[]')))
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
      -- reward covers the base item; paid add-ons are still charged
      v_unit := v_unit - it.price;
    end if;

    v_sub := v_sub + v_unit * v_qty;
    v_lines := v_lines || jsonb_build_object(
      'id', it.id, 'name', it.name, 'emoji', it.emoji, 'qty', v_qty, 'unit', round(v_unit,2),
      'flavors', to_jsonb(v_flv), 'mods', to_jsonb(v_mods), 'modNames', to_jsonb(v_modnames),
      'notes', left(coalesce(l->>'notes',''), 140),
      'reward', v_is_reward, 'cost', case when v_is_reward then rw.cost else 0 end);
    rw := null;
  end loop;

  if v_used > 0 then
    if c.points < v_used then raise exception 'POINTS' using hint = 'Not enough points for the rewards in your cart'; end if;
    update texas_bites.customers set points = points - v_used where phone = v_member;
  end if;

  v_tax := round(v_sub * s.tax_rate, 2);
  if v_member is not null then v_earn := floor(v_sub * s.points_per_dollar * v_mult); end if;

  insert into texas_bites.orders (name, phone, member, pickup_time, order_type, pay, lines, sub, tax, total, earn, points_used)
  values (v_name, coalesce(v_member, v_phone), v_member is not null,
          left(coalesce(p_order->>'time','ASAP'), 40),
          case when p_order->>'type' = 'Curbside' then 'Curbside' else 'Pickup' end,
          'Pay at pickup', v_lines, round(v_sub,2), v_tax, round(v_sub,2) + v_tax, v_earn, v_used)
  returning * into o;

  if v_used > 0 then
    insert into texas_bites.points_history (phone, delta, descr)
    values (v_member, -v_used, 'Redeemed on order #' || o.num);
  end if;

  return texas_bites.order_json(o);
end $$;

-- ---------- Staff -----------------------------------------------------
create or replace function public.tb_staff_login(p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_hash text; v_tok uuid;
begin
  if texas_bites.too_many_failures('staff') then
    return jsonb_build_object('error', 'Too many wrong PINs – wait 15 minutes');
  end if;
  select staff_pin_hash into v_hash from texas_bites.settings;
  if extensions.crypt(coalesce(p_pin,''), v_hash) <> v_hash then
    insert into texas_bites.pin_failures (scope) values ('staff');
    return jsonb_build_object('error', 'Wrong PIN');
  end if;
  delete from texas_bites.staff_sessions where expires_at < now();
  insert into texas_bites.staff_sessions default values returning token into v_tok;
  return jsonb_build_object('token', v_tok);
end $$;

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
    'members', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'phone', phone, 'points', points,
                                'lifetime', lifetime, 'tier', (texas_bites.tier_for(lifetime)).name) order by lifetime desc)
                         from (select * from texas_bites.customers order by lifetime desc limit 50) c), '[]'),
    'lastOrderId', (select max(id) from texas_bites.orders));
end $$;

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
    update texas_bites.customers set points = points + o.earn, lifetime = lifetime + o.sub where phone = o.phone;
    insert into texas_bites.points_history (phone, delta, descr) values (o.phone, o.earn, 'Order #' || o.num);
    update texas_bites.orders set points_awarded = true where id = o.id returning * into o;
  elsif p_status = 'cancelled' and o.member and o.points_used > 0 then
    update texas_bites.customers set points = points + o.points_used where phone = o.phone;
    insert into texas_bites.points_history (phone, delta, descr)
      values (o.phone, o.points_used, 'Refund – order #' || o.num || ' cancelled');
  end if;
  return texas_bites.order_json(o, true);
end $$;

create or replace function public.tb_staff_set_sold_out(p_token uuid, p_item text, p_sold_out boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  update texas_bites.menu_items set sold_out = p_sold_out where id = p_item;
end $$;

create or replace function public.tb_staff_set_paused(p_token uuid, p_paused boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  update texas_bites.settings set paused = p_paused, updated_at = now();
end $$;

-- Photo: a data:image/... URL (app resizes before upload, max ~600 KB) or https URL; null removes it
create or replace function public.tb_staff_set_photo(p_token uuid, p_item text, p_photo text) returns int
language plpgsql security definer set search_path = '' as $$
declare v int;
begin
  perform texas_bites.staff_ok(p_token);
  if p_photo is not null and not (p_photo ~ '^data:image/(jpeg|png|webp);base64,' or p_photo ~ '^https://') then
    raise exception 'BAD_PHOTO' using hint = 'Photo must be an image file or https link';
  end if;
  if length(coalesce(p_photo,'')) > 800000 then raise exception 'BAD_PHOTO' using hint = 'Photo is too large'; end if;
  update texas_bites.menu_items set photo = p_photo, photo_ver = photo_ver + 1 where id = p_item returning photo_ver into v;
  return v;
end $$;

create or replace function public.tb_staff_change_pin(p_token uuid, p_new_pin text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  if p_new_pin !~ '^\d{4,8}$' then raise exception 'BAD_PIN' using hint = 'PIN must be 4–8 digits'; end if;
  update texas_bites.settings set staff_pin_hash = extensions.crypt(p_new_pin, extensions.gen_salt('bf'));
  delete from texas_bites.staff_sessions where token <> p_token;
end $$;

create or replace function public.tb_staff_logout(p_token uuid) returns void
language sql security definer set search_path = '' as $$
  delete from texas_bites.staff_sessions where token = p_token
$$;

-- Cheap change check for polling: returns a fingerprint of orders/menu state
create or replace function public.tb_version() returns text
language sql stable security definer set search_path = '' as $$
  select concat_ws(':',
    (select coalesce(max(id),0) from texas_bites.orders),
    (select coalesce(extract(epoch from max(updated_at))::bigint,0) from texas_bites.orders),
    (select extract(epoch from updated_at)::bigint from texas_bites.settings),
    (select string_agg(id || sold_out::int || photo_ver, ',' order by id) from texas_bites.menu_items))
$$;

-- ---------- Permissions ----------------------------------------------
revoke all on all functions in schema texas_bites from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'tb\_%' loop
    execute format('revoke all on function %s from public', f.sig);
    execute format('grant execute on function %s to anon, authenticated', f.sig);
  end loop;
end $$;
