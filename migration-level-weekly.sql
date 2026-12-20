-- تعديل: اللفل أسبوعي. أول أسبوع برونزي، وساعة الحساب نسبة الأسبوع بتحدد لفل الأسبوع اللي بعده
alter table public.payouts add column week_rate numeric(5,1), add column lvl int not null default 0;
drop function public.team_stats();
drop function public.emp_level(uuid);
-- اللفل بيتحسب كل أسبوع لوحده. الأسبوع = من آخر مرة الموظف اتحاسب فيها.
-- أول أسبوع برونزي، وساعة الحساب نسبة تأكيد الأسبوع بتتثبت وبتحدد لفله طول الأسبوع اللي بعده.
create function public.level_of(p_rate numeric, p_count int) returns int
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; l jsonb; i int := 0; r int := 0;
begin
  select * into s from public.settings where id = 1;
  for l in select * from jsonb_array_elements(s.levels) loop
    if i > 0 and p_rate >= (l->>'min_rate')::numeric and p_count >= (l->>'min_delivered')::int then r := i; end if;
    i := i + 1;
  end loop;
  return r;
end $$;

-- نسبة التأكيد في الأسبوع ده: اللي أكده ÷ اللي جاله واتقفل (اتأكد أو اتلغى). جاله 10 وأكد 9 = 90%
create function public.week_stat(p uuid, out rate numeric, out billed int)
language plpgsql stable security definer set search_path = '' as $$
declare since timestamptz;
begin
  select max(created_at) into since from public.payouts where employee_id = p;
  select round(100.0 * count(*) filter (where o.status <> 'cancelled') / nullif(count(*), 0), 1) into rate
    from public.orders o where o.employee_id = p and o.created_at > coalesce(since, '-infinity')
      and o.status in ('confirmed','shipped','delivered','returned','cancelled');
  select count(*) into billed from public.orders o where o.employee_id = p and o.commission is not null and o.payout_id is null;
end $$;

-- lvl/pay = لفل الأسبوع ده (متثبت من آخر حساب). rate = نسبة الأسبوع ده لحد دلوقتي، next_lvl = لفله الأسبوع الجاي لو فضل كده
create function public.emp_level(p uuid, out rate numeric, out delivered int, out lvl int, out pay numeric,
  out prev_rate numeric, out next_lvl int)
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; w record;
begin
  select * into s from public.settings where id = 1;
  select * into w from public.week_stat(p);
  rate := w.rate; delivered := w.billed;
  select x.week_rate, x.lvl into prev_rate, lvl from public.payouts x where x.employee_id = p order by x.created_at desc limit 1;
  lvl := least(greatest(coalesce(lvl, 0), 0), jsonb_array_length(s.levels) - 1);
  pay := (s.levels->lvl->>'pay')::numeric;
  next_lvl := public.level_of(rate, delivered);
end $$;

-- أرقام الفريق. الموظف بيشوف ترتيب زمايله، من غير فلوسهم.
create function public.team_stats() returns table(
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
    case when m.id = auth.uid() or public.is_admin()
      then count(o.id) filter (where o.commission is not null and o.payout_id is null) end,
    case when m.id = auth.uid() or public.is_admin()
      then coalesce(sum(o.commission) filter (where o.commission is not null and o.payout_id is null), 0) end
  from public.members m
  left join public.orders o on o.employee_id = m.id
  cross join lateral public.emp_level(m.id) e
  where public.is_active() and (m.active or public.is_admin())
  group by m.id, e.rate, e.lvl, e.pay, e.delivered, e.prev_rate, e.next_lvl
$$;

create or replace function public.pay_employee(p_employee uuid, p_expected numeric, p_adjust numeric default 0, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare c int; s numeric; pid uuid; w record;
begin
  perform public.need_admin();
  perform 1 from public.members where id = p_employee for update;
  perform 1 from public.orders where employee_id = p_employee and commission is not null and payout_id is null for update;
  select count(*), coalesce(sum(commission), 0) into c, s from public.orders
    where employee_id = p_employee and commission is not null and payout_id is null;
  if s <> p_expected then raise exception 'الحساب اتغير، راجع الرقم الجديد'; end if;
  if c = 0 and coalesce(p_adjust, 0) = 0 then raise exception 'مفيش حاجة تتحاسب عليها'; end if;
  if s + coalesce(p_adjust, 0) < 0 then raise exception 'الخصم أكبر من الحساب'; end if;
  select * into w from public.week_stat(p_employee);
  insert into public.payouts(employee_id, orders_count, orders_sum, adjust, total, note, week_rate, lvl)
    values (p_employee, c, s, coalesce(p_adjust, 0), s + coalesce(p_adjust, 0), p_note, w.rate, public.level_of(w.rate, w.billed))
    returning id into pid;
  update public.orders set payout_id = pid
    where employee_id = p_employee and commission is not null and payout_id is null;
end $$;


revoke execute on function public.level_of(numeric,int), public.week_stat(uuid), public.emp_level(uuid), public.team_stats() from public, anon, authenticated;
grant execute on function public.team_stats() to authenticated;
