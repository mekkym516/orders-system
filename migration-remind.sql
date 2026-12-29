-- تعديل: تنبيه متكرر للأوردر الواقف، حتى والموبايل مقفول
-- موظف التأكيد: لو الشفت مفتوح وأوردر محدش كلمه، كل 10 دقايق لحد 4 مرات، وبعدها المدير بيتبلغ مرة.
-- موظف الشحن: من 12 لـ 2 (وقت مكالمات قبل الشحن)، كل 20 دقيقة طول ما في عملاء لازم يتكلموا.
-- أوردر من غير موظف نص ساعة (محدش فاتح شفت): المدير بيتبلغ مرة. المدير بيتبلغ من 10 الصبح لـ 11 بالليل بس.
alter table public.orders add column if not exists remind_at timestamptz, add column if not exists reminds int not null default 0;

create or replace function public.remind_reset() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status or new.employee_id is distinct from old.employee_id then
    new.remind_at := now(); new.reminds := 0;
  end if;
  return new;
end $$;
drop trigger if exists remind_reset on public.orders;
create trigger remind_reset before insert or update of status, employee_id on public.orders for each row execute function public.remind_reset();

create or replace function public.push_targets(p_order uuid, p_kind text)
returns table(endpoint text, p256dh text, auth text, title text, body text)
language sql stable security definer set search_path = '' as $$
  select s.endpoint, s.p256dh, s.auth,
    case p_kind when 'remind' then '🔴 عميل مستني مكالمتك!' when 'remind_ship' then '🔴 كلم عملاء الشحن دلوقتي!'
      when 'late' then '⚠️ أوردر واقف ومحدش كلمه' when 'orphan' then '⚠️ أوردر من غير موظف، محدش فاتح شفت'
      else case when m.role = 'admin' then 'أوردر جديد وصل' when m.role = 'shipper' then '🔔 أوردر جاهز للشحن' else '🔔 جالك أوردر جديد' end end,
    concat_ws(' · ', o.customer, trim_scale(o.amount)::text || ' ج', o.city)
  from public.orders o
  join public.members m on m.active and (
    (p_kind = 'new' and (m.role = 'admin' or m.id = o.employee_id)) or
    (p_kind in ('assigned','remind') and m.id = o.employee_id) or
    (p_kind in ('confirmed','remind_ship') and m.role = 'shipper') or
    (p_kind in ('late','orphan') and m.role = 'admin'))
  join public.push_subs s on s.member_id = m.id
  where o.id = p_order
$$;

create or replace function public.remind_orders() returns int
language plpgsql security definer set search_path = '' as $$
declare c public.push_conf; r record; n int := 0; t time := (now() at time zone 'Africa/Cairo')::time; today date := (now() at time zone 'Africa/Cairo')::date;
begin
  select * into c from public.push_conf where id = 1;
  if c.url is null then return 0; end if;
  for r in
    -- إشعار واحد لكل موظف في المرة، مش واحد لكل أوردر
    (select distinct on (o.employee_id) o.id, 'remind' as kind from public.orders o
      where o.status = 'new' and o.reminds < 4 and o.remind_at <= now() - interval '10 minutes'
        and exists (select 1 from public.shifts s where s.employee_id = o.employee_id and s.ended_at is null)
      order by o.employee_id, o.remind_at)
    union all
    (select o.id, 'remind_ship' from public.orders o cross join lateral public.no_answers(o.calls, 'pre') a
      where t between '12:00' and '14:00' and o.status = 'confirmed' and o.ship_ready_at is null and o.code is null
        and (o.postponed_until is null or o.postponed_until <= today)
        and a.n < 3 and (a.last_at is null or a.last_at <= now() - interval '30 minutes')
        and not exists (select 1 from jsonb_array_elements(o.calls) x where (x->>'ok')::boolean and x->>'phase' = 'pre' and x->>'reset' is null
          and (x->>'at')::timestamptz > coalesce(a.last_at, '-infinity'))
        and not exists (select 1 from public.orders z where z.status = 'confirmed' and z.ship_ready_at is null and z.reminds > 0 and z.remind_at > now() - interval '20 minutes')
      order by o.created_at limit 1)
    union all
    (select o.id, 'late' from public.orders o where t between '10:00' and '23:00' and o.status = 'new' and o.employee_id is not null and o.reminds = 4
        and o.remind_at <= now() - interval '10 minutes' order by o.remind_at limit 1)
    union all
    (select o.id, 'orphan' from public.orders o where t between '10:00' and '23:00' and o.status = 'new' and o.employee_id is null and o.reminds = 0
        and o.remind_at <= now() - interval '30 minutes' order by o.remind_at limit 1)
  loop
    perform net.http_post(url := c.url, body := jsonb_build_object('order', r.id, 'kind', r.kind),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-key', c.hook));
    n := n + 1;
    if r.kind = 'remind' then
      update public.orders o set reminds = o.reminds + 1, remind_at = now() where o.status = 'new' and o.reminds < 4
        and o.remind_at <= now() - interval '5 minutes' and o.employee_id = (select employee_id from public.orders where id = r.id);
    elsif r.kind = 'remind_ship' then update public.orders set reminds = reminds + 1, remind_at = now() where id = r.id;
    elsif r.kind = 'late' then update public.orders set reminds = 5 where status = 'new' and employee_id is not null and reminds = 4;
    else update public.orders set reminds = 9 where status = 'new' and employee_id is null and reminds = 0; end if;
  end loop;
  return n;
end $$;
revoke all on function public.remind_orders(), public.remind_reset() from public, anon, authenticated;

create extension if not exists pg_cron;
select cron.schedule('remind-orders', '*/5 * * * *', 'select public.remind_orders()');
