-- تعديل: الطلبات المفقودة من إيزي أوردر

alter table public.orders add column if not exists missed boolean not null default false;

create or replace function public.ingest_order(p_ext text, p_no text, p_customer text, p_phone text, p_city text,
  p_address text, p_amount numeric, p_items text) returns void
language plpgsql security definer set search_path = '' as $$
declare e uuid; sh uuid; n text := public.clean_code(p_no);
begin
  perform pg_advisory_xact_lock(772);
  if exists(select 1 from public.orders where ext_id = p_ext) then return; end if;
  if n = '' or exists(select 1 from public.orders where order_no = n) then
    n := 'EO-' || nextval('public.import_no');
  end if;
  select s.employee_id, s.id into e, sh from public.shifts s
    join public.members m on m.id = s.employee_id and m.active and m.role = 'employee'
    where s.ended_at is null
    order by (select count(*) from public.orders o where o.employee_id = s.employee_id and o.status in ('new','no_answer','postponed')),
      (select max(o.created_at) from public.orders o where o.employee_id = s.employee_id) nulls first
    limit 1;
  insert into public.orders(order_no, ext_id, customer, phone, city, address, amount, items, employee_id, shift_id)
  values (n, p_ext, coalesce(nullif(trim(p_customer), ''), 'من غير اسم'), p_phone, p_city, p_address, p_amount, p_items, e, sh);
  -- العميل كمّل طلبه: المفقود بتاعه اللي لسه محدش كلمه ملوش لازمة
  if length(right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10)) = 10 then
    delete from public.orders o where o.missed and o.status = 'new' and o.created_at > now() - interval '14 days'
      and right(regexp_replace(coalesce(o.phone, ''), '\D', '', 'g'), 10) = right(regexp_replace(p_phone, '\D', '', 'g'), 10)
      and not exists (select 1 from public.order_shots x where x.order_id = o.id);
  end if;
end $$;

-- الطلبات المفقودة من إيزي أوردر: المدير بيرفع ملف التصدير، وبتتوزع على الموظفين زي العادي
-- لو نفس التليفون جه في آخر 14 يوم (مفقود أو أوردر عادي) مش بيتكرر
create function public.import_missed(p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; ph text; added int := 0; dup int := 0; bad int := 0; e uuid; sh uuid; a text;
begin
  perform public.need_admin();
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'الملف فاضي'; end if;
  if jsonb_array_length(p_rows) > 2000 then raise exception 'الملف فيه أكتر من 2000 طلب، قسّمه'; end if;
  perform pg_advisory_xact_lock(772);
  for r in select * from jsonb_array_elements(p_rows) loop
    ph := right(regexp_replace(coalesce(r->>'phone', ''), '\D', '', 'g'), 10);
    if length(ph) < 10 then bad := bad + 1; continue; end if;
    if exists (select 1 from public.orders o where o.created_at > now() - interval '14 days'
               and right(regexp_replace(coalesce(o.phone, ''), '\D', '', 'g'), 10) = ph) then dup := dup + 1; continue; end if;
    e := null; sh := null;
    select s.employee_id, s.id into e, sh from public.shifts s
      join public.members m on m.id = s.employee_id and m.active and m.role = 'employee'
      where s.ended_at is null
      order by (select count(*) from public.orders o where o.employee_id = s.employee_id and o.status in ('new','no_answer','postponed')),
        (select max(o.created_at) from public.orders o where o.employee_id = s.employee_id) nulls first
      limit 1;
    a := regexp_replace(coalesce(r->>'amount', ''), '[^0-9.]', '', 'g');
    insert into public.orders(order_no, customer, phone, city, address, amount, items, employee_id, shift_id, missed)
    values ('MS-' || nextval('public.import_no'), left(coalesce(nullif(trim(r->>'name'), ''), 'من غير اسم'), 120), left(r->>'phone', 40),
      left(nullif(trim(r->>'city'), ''), 80), left(nullif(trim(r->>'address'), ''), 300),
      case when a ~ '^[0-9]+(\.[0-9]+)?$' and a::numeric <= 1000000 then a::numeric end, left(nullif(trim(r->>'items'), ''), 500), e, sh, true);
    added := added + 1;
  end loop;
  return jsonb_build_object('added', added, 'dup', dup, 'bad', bad);
end $$;

create or replace function public.week_stat(p uuid, out rate numeric, out billed int)
language plpgsql stable security definer set search_path = '' as $$
declare since timestamptz;
begin
  select max(created_at) into since from public.payouts where employee_id = p;
  select round(100.0 * count(*) filter (where o.status <> 'cancelled') / nullif(count(*), 0), 1) into rate
    from public.orders o where o.employee_id = p and o.created_at > coalesce(since, '-infinity')
      and o.status in ('confirmed','shipped','delivered','returned','cancelled') and not (o.missed and o.status = 'cancelled');
  select count(*) into billed from public.orders o where o.employee_id = p and o.commission is not null and o.payout_id is null;
end $$;

create or replace function public.push_notify() returns trigger
language plpgsql security definer set search_path = '' as $$
declare k text; c public.push_conf;
begin
  k := case
    when tg_op = 'INSERT' and new.status = 'new' and new.missed then case when new.employee_id is not null then 'assigned' end
    when tg_op = 'INSERT' and new.status = 'new' then 'new'
    when tg_op = 'INSERT' and new.status = 'confirmed' then 'confirmed'
    when tg_op = 'UPDATE' and new.status = 'confirmed' and old.status in ('new','no_answer','postponed','cancelled') then 'confirmed'
    when tg_op = 'UPDATE' and new.status = 'new' and new.employee_id is not null and new.employee_id is distinct from old.employee_id then 'assigned'
  end;
  if k is null then return null; end if;
  select * into c from public.push_conf where id = 1;
  if c.url is null or not exists (select 1 from public.push_subs) then return null; end if;
  perform net.http_post(url := c.url, body := jsonb_build_object('order', new.id, 'kind', k),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-key', c.hook));
  return null;
exception when others then return null;   -- الإشعار عمره ما يوقف الأوردر
end $$;

revoke execute on function public.import_missed(jsonb) from public, anon;
grant execute on function public.import_missed(jsonb) to authenticated;
