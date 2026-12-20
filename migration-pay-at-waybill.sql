-- تعديل: فلوس الموظف بتنزل أول ما الأوردر تتعمله بوليصة، مش لما يتسلم

create or replace function public.team_stats() returns table(
  id uuid, name text, role text, active boolean, open_shift timestamptz,
  waiting bigint, confirmed bigint, shipped bigint, delivered bigint, returned bigint,
  excused bigint, cancelled bigint, rate numeric, lvl int, pay numeric,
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
    e.rate, e.lvl, e.pay,
    case when m.id = auth.uid() or public.is_admin()
      then count(o.id) filter (where o.commission is not null and o.payout_id is null) end,
    case when m.id = auth.uid() or public.is_admin()
      then coalesce(sum(o.commission) filter (where o.commission is not null and o.payout_id is null), 0) end
  from public.members m
  left join public.orders o on o.employee_id = m.id
  cross join lateral public.emp_level(m.id) e
  where public.is_active() and (m.active or public.is_admin())
  group by m.id, e.rate, e.lvl, e.pay
$$;


create or replace function public.resolve_codes(p_codes text[], p_result text, p_reason text default null, p_counted boolean default true)
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  if p_result not in ('delivered','returned') then raise exception 'حالة غلط'; end if;
  update public.orders o set
    status = p_result, resolved_at = now(),
    counted = case when p_result = 'returned' then p_counted else true end,
    return_reason = case when p_result = 'returned' then p_reason end
  where o.status = 'shipped' and o.code in (select public.clean_code(x) from unnest(p_codes) x);
  get diagnostics n = row_count;
  return n;
end $$;


create or replace function public.undo_resolve(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  update public.orders set status = 'shipped', resolved_at = null,
    return_reason = null, counted = true
  where id = p_id and status in ('delivered','returned');
  if not found then raise exception 'الأوردر ده مش متأكد تسليمه'; end if;
end $$;


create or replace function public.pay_employee(p_employee uuid, p_expected numeric, p_adjust numeric default 0, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare c int; s numeric; pid uuid;
begin
  perform public.need_admin();
  perform 1 from public.members where id = p_employee for update;
  perform 1 from public.orders where employee_id = p_employee and commission is not null and payout_id is null for update;
  select count(*), coalesce(sum(commission), 0) into c, s from public.orders
    where employee_id = p_employee and commission is not null and payout_id is null;
  if s <> p_expected then raise exception 'الحساب اتغير، راجع الرقم الجديد'; end if;
  if c = 0 and coalesce(p_adjust, 0) = 0 then raise exception 'مفيش حاجة تتحاسب عليها'; end if;
  if s + coalesce(p_adjust, 0) < 0 then raise exception 'الخصم أكبر من الحساب'; end if;
  insert into public.payouts(employee_id, orders_count, orders_sum, adjust, total, note)
    values (p_employee, c, s, coalesce(p_adjust, 0), s + coalesce(p_adjust, 0), p_note) returning id into pid;
  update public.orders set payout_id = pid
    where employee_id = p_employee and commission is not null and payout_id is null;
end $$;


create or replace function public.credit_on_waybill() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.code is not null and (tg_op = 'INSERT' or old.code is null)
     and new.commission is null and new.employee_id is not null then
    new.commission := (select e.pay from public.emp_level(new.employee_id) e);
  elsif new.code is null and tg_op = 'UPDATE' and old.code is not null and new.payout_id is null then
    new.commission := null;   -- البوليصة اتلغت قبل الحساب
  end if;
  return new;
end $$;


drop trigger if exists credit_on_waybill on public.orders;
create trigger credit_on_waybill before insert or update of code on public.orders
  for each row execute function public.credit_on_waybill();

-- الأوردرات اللي ليها بوليصة من قبل التعديل
update public.orders o set commission = (select e.pay from public.emp_level(o.employee_id) e)
  where o.code is not null and o.commission is null and o.employee_id is not null;
