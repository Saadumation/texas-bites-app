-- =====================================================================
-- Texas Bites – staff "Download backup" (everything except secrets)
-- Left out on purpose: customer/staff PIN hashes, login sessions, device hashes.
-- The nightly database backup (GitHub Actions) has the complete copy.
-- =====================================================================
create or replace function public.tb_staff_backup(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform texas_bites.staff_ok(p_token);
  return jsonb_build_object(
    'app', 'Texas Bites', 'version', 1, 'exportedAt', now(),
    'settings',       (select to_jsonb(s) - 'staff_pin_hash' from texas_bites.settings s),
    'hours',          coalesce((select jsonb_agg(to_jsonb(h) order by dow) from texas_bites.hours h), '[]'),
    'closures',       coalesce((select jsonb_agg(to_jsonb(c) order by day) from texas_bites.closures c), '[]'),
    'menu_items',     coalesce((select jsonb_agg(to_jsonb(m) order by sort, id) from texas_bites.menu_items m), '[]'),
    'mods',           coalesce((select jsonb_agg(to_jsonb(m) order by group_id, sort) from texas_bites.mods m), '[]'),
    'flavors',        coalesce((select jsonb_agg(to_jsonb(f) order by sort) from texas_bites.flavors f), '[]'),
    'rewards',        coalesce((select jsonb_agg(to_jsonb(r) order by cost) from texas_bites.rewards r), '[]'),
    'tiers',          coalesce((select jsonb_agg(to_jsonb(t) order by min_spend) from texas_bites.tiers t), '[]'),
    'deals',          coalesce((select jsonb_agg(to_jsonb(d) order by id) from texas_bites.deals d), '[]'),
    'customers',      coalesce((select jsonb_agg(to_jsonb(c) - 'pin_hash' - 'ip_hash' order by created_at) from texas_bites.customers c), '[]'),
    'points_history', coalesce((select jsonb_agg(to_jsonb(p) order by id) from texas_bites.points_history p), '[]'),
    'orders',         coalesce((select jsonb_agg(to_jsonb(o) - 'ip_hash' - 'track_token' order by id) from texas_bites.orders o), '[]'),
    'blocked_phones', coalesce((select jsonb_agg(to_jsonb(b) order by created_at) from texas_bites.blocked_phones b), '[]'));
end $$;

revoke all on function public.tb_staff_backup(uuid) from public;
grant execute on function public.tb_staff_backup(uuid) to anon, authenticated;
