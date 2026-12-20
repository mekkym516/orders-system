-- تعديل: اللفل بيعلى بعدد البواليص (زي الفلوس)، والنسبة شرط بس لما يبقى فيه نتايج من بوسطة
-- نسبة التسليم من آخر N أوردر اتشحنوا واتقفلوا (الملغي قبل الشحن مش داخل)
create or replace function public.emp_level(p uuid, out rate numeric, out delivered int, out lvl int, out pay numeric)
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; l jsonb; i int := 0;
begin
  select * into s from public.settings where id = 1;
  select round(100.0 * count(*) filter (where x.status = 'delivered') / nullif(count(*), 0), 1) into rate
    from (select o.status from public.orders o
          where o.employee_id = p and (o.status = 'delivered' or (o.status = 'returned' and o.counted))
          order by o.resolved_at desc, o.id limit s.rate_window) x;
  -- العدد = البواليص اللي اتعملت لأوردراته (زي الفلوس بالظبط)
  select count(*) into delivered from public.orders o where o.employee_id = p and o.commission is not null;
  lvl := 0; pay := (s.levels->0->>'pay')::numeric;
  for l in select * from jsonb_array_elements(s.levels) loop
    if i > 0 and (rate is null or rate >= (l->>'min_rate')::numeric) and delivered >= (l->>'min_delivered')::int then
      lvl := i; pay := (l->>'pay')::numeric;
    end if;
    i := i + 1;
  end loop;
end $$;

-- أرقام الفريق. الموظف بيشوف ترتيب زمايله، من غير فلوسهم.
drop function public.team_stats();
create function public.team_stats() returns table(
  id uuid, name text, role text, active boolean, open_shift timestamptz,
  waiting bigint, confirmed bigint, shipped bigint, delivered bigint, returned bigint,
  excused bigint, cancelled bigint, rate numeric, lvl int, pay numeric, billed int,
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
    e.rate, e.lvl, e.pay, e.delivered,
    case when m.id = auth.uid() or public.is_admin()
      then count(o.id) filter (where o.commission is not null and o.payout_id is null) end,
    case when m.id = auth.uid() or public.is_admin()
      then coalesce(sum(o.commission) filter (where o.commission is not null and o.payout_id is null), 0) end
  from public.members m
  left join public.orders o on o.employee_id = m.id
  cross join lateral public.emp_level(m.id) e
  where public.is_active() and (m.active or public.is_admin())
  group by m.id, e.rate, e.lvl, e.pay, e.delivered
$$;

revoke execute on function public.team_stats() from public, anon;
grant execute on function public.team_stats() to authenticated;
