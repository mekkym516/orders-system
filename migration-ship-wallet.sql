-- تعديل: محفظة ولفلات موظف الشحن

alter table public.settings add column if not exists ship_levels jsonb not null default '[{"name":"برونزي","min_rate":0,"min_delivered":0,"pay":5},{"name":"فضي","min_rate":80,"min_delivered":0,"pay":10},{"name":"ذهبي","min_rate":90,"min_delivered":0,"pay":20}]';

alter table public.orders add column if not exists shipper_id uuid references public.members(id), add column if not exists ship_commission numeric(12,2), add column if not exists ship_payout_id uuid;

drop function if exists public.level_of(numeric, int);

create function public.level_of(p_rate numeric, p_count int, p_levels jsonb default null) returns int
language plpgsql stable security definer set search_path = '' as $$
declare l jsonb; i int := 0; r int := 0;
begin
  for l in select * from jsonb_array_elements(coalesce(p_levels, (select levels from public.settings where id = 1))) loop
    if i > 0 and p_rate >= (l->>'min_rate')::numeric and p_count >= (l->>'min_delivered')::int then r := i; end if;
    i := i + 1;
  end loop;
  return r;
end $$;

create or replace function public.week_stat(p uuid, out rate numeric, out billed int)
language plpgsql stable security definer set search_path = '' as $$
declare since timestamptz;
begin
  select max(created_at) into since from public.payouts where employee_id = p;
  if (select role from public.members where id = p) = 'shipper' then
    -- موظف الشحن: نسبة التسليم من شحناته اللي اتقفلت الأسبوع ده
    select round(100.0 * count(*) filter (where o.status = 'delivered') / nullif(count(*), 0), 1) into rate
      from public.orders o where o.shipper_id = p and o.resolved_at > coalesce(since, '-infinity')
        and (o.status = 'delivered' or (o.status = 'returned' and o.counted));
    select count(*) into billed from public.orders o where o.shipper_id = p and o.ship_commission is not null and o.ship_payout_id is null;
    return;
  end if;
  select round(100.0 * count(*) filter (where o.status <> 'cancelled') / nullif(count(*), 0), 1) into rate
    from public.orders o where o.employee_id = p and o.created_at > coalesce(since, '-infinity')
      and o.status in ('confirmed','shipped','delivered','returned','cancelled') and not (o.missed and o.status = 'cancelled');
  select count(*) into billed from public.orders o where o.employee_id = p and o.commission is not null and o.payout_id is null;
end $$;

create or replace function public.emp_level(p uuid, out rate numeric, out delivered int, out lvl int, out pay numeric,
  out prev_rate numeric, out next_lvl int)
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; w record; lv jsonb;
begin
  select * into s from public.settings where id = 1;
  lv := case when (select role from public.members where id = p) = 'shipper' then s.ship_levels else s.levels end;
  select * into w from public.week_stat(p);
  rate := w.rate; delivered := w.billed;
  select x.week_rate, x.lvl into prev_rate, lvl from public.payouts x where x.employee_id = p order by x.created_at desc limit 1;
  lvl := least(greatest(coalesce(lvl, 0), 0), jsonb_array_length(lv) - 1);
  pay := (lv->lvl->>'pay')::numeric;
  next_lvl := public.level_of(rate, delivered, lv);
end $$;

create or replace function public.team_stats() returns table(
  id uuid, name text, role text, active boolean, open_shift timestamptz,
  waiting bigint, confirmed bigint, shipped bigint, delivered bigint, returned bigint,
  excused bigint, cancelled bigint, rate numeric, lvl int, pay numeric, billed int,
  prev_rate numeric, next_lvl int,
  unpaid_count bigint, unpaid_sum numeric)
language sql stable security definer set search_path = '' as $$
  select m.id, m.name, m.role, m.active,
    (select s.started_at from public.shifts s where s.employee_id = m.id and s.ended_at is null),
    count(o.id) filter (where o.status in ('new','no_answer','postponed')),
    count(o.id) filter (where o.status = 'confirmed'),
    count(o.id) filter (where o.status = 'shipped'),
    count(o.id) filter (where o.status = 'delivered'),
    count(o.id) filter (where o.status = 'returned' and o.counted),
    count(o.id) filter (where o.status = 'returned' and not o.counted),
    count(o.id) filter (where o.status = 'cancelled'),
    e.rate, e.lvl, e.pay, e.delivered, e.prev_rate, e.next_lvl,
    case when not (m.id = auth.uid() or public.is_admin()) then null
      when m.role = 'shipper' then (select count(*) from public.orders x where x.shipper_id = m.id and x.ship_commission is not null and x.ship_payout_id is null)
      else count(o.id) filter (where o.commission is not null and o.payout_id is null) end,
    case when not (m.id = auth.uid() or public.is_admin()) then null
      when m.role = 'shipper' then (select coalesce(sum(x.ship_commission), 0) from public.orders x where x.shipper_id = m.id and x.ship_commission is not null and x.ship_payout_id is null)
      else coalesce(sum(o.commission) filter (where o.commission is not null and o.payout_id is null), 0) end
  from public.members m
  left join public.orders o on o.employee_id = m.id
  cross join lateral public.emp_level(m.id) e
  where public.is_active() and (m.active or public.is_admin())
  group by m.id, e.rate, e.lvl, e.pay, e.delivered, e.prev_rate, e.next_lvl
$$;

create or replace function public.pay_employee(p_employee uuid, p_expected numeric, p_adjust numeric default 0, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare c int; s numeric; pid uuid; w record; shp boolean; lv jsonb;
begin
  perform public.need_admin();
  perform 1 from public.members where id = p_employee for update;
  shp := (select role from public.members where id = p_employee) = 'shipper';
  lv := (select case when shp then ship_levels else levels end from public.settings where id = 1);
  if shp then
    perform 1 from public.orders where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null for update;
    select count(*), coalesce(sum(ship_commission), 0) into c, s from public.orders
      where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null;
  else
    perform 1 from public.orders where employee_id = p_employee and commission is not null and payout_id is null for update;
    select count(*), coalesce(sum(commission), 0) into c, s from public.orders
      where employee_id = p_employee and commission is not null and payout_id is null;
  end if;
  if s <> p_expected then raise exception 'الحساب اتغير، راجع الرقم الجديد'; end if;
  if c = 0 and coalesce(p_adjust, 0) = 0 then raise exception 'مفيش حاجة تتحاسب عليها'; end if;
  if s + coalesce(p_adjust, 0) < 0 then raise exception 'الخصم أكبر من الحساب'; end if;
  select * into w from public.week_stat(p_employee);
  insert into public.payouts(employee_id, orders_count, orders_sum, adjust, total, note, week_rate, lvl)
    values (p_employee, c, s, coalesce(p_adjust, 0), s + coalesce(p_adjust, 0), p_note, w.rate, public.level_of(w.rate, w.billed, lv))
    returning id into pid;
  if shp then
    update public.orders set ship_payout_id = pid
      where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null;
  else
    update public.orders set payout_id = pid
      where employee_id = p_employee and commission is not null and payout_id is null;
  end if;
end $$;

create function public.save_ship_levels(p_levels jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare l jsonb;
begin
  perform public.need_admin();
  if jsonb_typeof(p_levels) <> 'array' or jsonb_array_length(p_levels) < 1 then raise exception 'لازم لفل واحد على الأقل'; end if;
  for l in select * from jsonb_array_elements(p_levels) loop
    if coalesce(trim(l->>'name'), '') = '' or coalesce((l->>'pay')::numeric, -1) < 0
      or coalesce((l->>'min_rate')::numeric, -1) not between 0 and 100
      or coalesce((l->>'min_delivered')::int, -1) < 0 then raise exception 'راجع أرقام اللفلات'; end if;
  end loop;
  update public.settings set ship_levels = p_levels where id = 1;
end $$;

create or replace function public.ship_ready(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  update public.orders set ship_ready_at = now(), postponed_until = null,
    shipper_id = case when public.is_shipper() then auth.uid() end
  where id = p_id and status = 'confirmed' and ship_ready_at is null;
  if not found then raise exception 'الأوردر ده اتغيرت حالته'; end if;
end $$;

create or replace function public.credit_on_waybill() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- أي أوردر اتعمله بوليصة بقى في التجهيز، واللي رجع للمكالمات من غير بوليصة بيطلع منه
  if new.code is not null and new.ship_ready_at is null then new.ship_ready_at := now();
  elsif new.code is null and new.status in ('new','no_answer','postponed','cancelled') then new.ship_ready_at := null; end if;
  -- موظف الشحن بياخد فلوسه لما العميل يستلم
  if new.ship_payout_id is null then
    if new.status = 'delivered' and new.shipper_id is not null then
      if new.ship_commission is null then new.ship_commission := (select e.pay from public.emp_level(new.shipper_id) e); end if;
    else new.ship_commission := null; end if;
  end if;
  if new.payout_id is not null then return new; end if;   -- اتحاسب خلاص
  if new.code is null or new.status = 'cancelled' then
    new.commission := null;   -- البوليصة اتشالت أو العميل لغى قبل الشحن: مش أوردر مؤكد
  elsif new.commission is null and new.employee_id is not null then
    new.commission := (select e.pay from public.emp_level(new.employee_id) e);
  end if;
  return new;
end $$;

drop policy r on public.orders;

create policy r on public.orders   for select to authenticated using (public.is_admin() or (employee_id = auth.uid() and public.is_active()) or public.ship_visible(status, resolved_at) or (shipper_id = auth.uid() and public.is_active()));

revoke execute on function public.level_of(numeric,int,jsonb), public.save_ship_levels(jsonb) from public, anon, authenticated;
grant execute on function public.save_ship_levels(jsonb) to authenticated;
