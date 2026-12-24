-- نسبة استلام العميل + التذاكر والشكاوي + متابعة الأوردرات + الحذف للمدير بس

-- 1) نسبة استلام العميل: من كل الشحنات اللي اتقفلت على نفس رقم التليفون (آخر 10 أرقام)
create or replace function public.phone_key(p text) returns text
language sql immutable as
$$ select right(regexp_replace(translate(coalesce(p, ''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g'), 10) $$;
create index if not exists orders_phone_key on public.orders (public.phone_key(phone));

create or replace function public.phone_rates(p_phones text[]) returns table(phone text, delivered int, returned int)
language sql stable security definer set search_path = '' as $$
  select k, count(*) filter (where o.status = 'delivered')::int, count(*) filter (where o.status = 'returned')::int
  from (select distinct public.phone_key(x) k from unnest(p_phones) x) p
  join public.orders o on public.phone_key(o.phone) = p.k
  where public.is_active() and length(p.k) = 10 and o.status in ('delivered','returned')
  group by k $$;

-- 2) التذاكر والشكاوي (المدير وموظف الشحن)
create table if not exists public.tickets (
  id uuid primary key default gen_random_uuid(),
  order_id uuid references public.orders(id) on delete set null,
  order_no text, customer text, phone text, code text,   -- نسخة من بيانات الأوردر وقت الشكوى
  kind text not null,
  note text,
  bosta_ref text,                                         -- رقم التذكرة عند بوسطة
  status text not null default 'open' check (status in ('open','sent','closed')),
  by uuid references public.members(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  closed_at timestamptz
);
create index if not exists tickets_status on public.tickets(status, created_at desc);
alter table public.tickets enable row level security;
drop policy if exists r on public.tickets;
create policy r on public.tickets for select to authenticated using (public.is_admin() or public.is_shipper());
revoke all on public.tickets from anon, authenticated;
grant select on public.tickets to authenticated;

create or replace function public.add_ticket(p_order uuid, p_kind text, p_note text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare t uuid; o public.orders;
begin
  perform public.need_ship();
  if length(trim(coalesce(p_kind, ''))) < 2 then raise exception 'اختار نوع الشكوى'; end if;
  select * into o from public.orders where id = p_order;
  if not found then raise exception 'الأوردر ده مش موجود'; end if;
  insert into public.tickets(order_id, order_no, customer, phone, code, kind, note, by)
  values (o.id, o.order_no, o.customer, o.phone, o.code, left(trim(p_kind), 60), nullif(left(trim(coalesce(p_note, '')), 1000), ''), auth.uid())
  returning id into t;
  return t;
end $$;

create or replace function public.set_ticket(p_id uuid, p_status text, p_ref text, p_note text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  if p_status not in ('open','sent','closed') then raise exception 'حالة غلط'; end if;
  update public.tickets set status = p_status, bosta_ref = nullif(left(trim(coalesce(p_ref, '')), 60), ''),
    note = nullif(left(trim(coalesce(p_note, '')), 1000), ''), updated_at = now(),
    closed_at = case when p_status = 'closed' then coalesce(closed_at, now()) end
  where id = p_id;
  if not found then raise exception 'التذكرة دي مش موجودة'; end if;
end $$;

-- 3) متابعة الأوردرات: كل اللي اتأكد من آخر p_days يوم، واللي لسه شغال مهما كان قديم
create or replace function public.track_orders(p_days int) returns setof public.orders
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.need_ship();
  return query select * from public.orders o
  where (o.status in ('confirmed','shipped')
     or (o.status in ('delivered','returned') and coalesce(o.resolved_at, o.created_at) > now() - make_interval(days => greatest(1, least(p_days, 120))))
     or (o.status = 'cancelled' and (o.code is not null or o.cancel_note is not null or o.ship_ready_at is not null)
         and o.created_at > now() - make_interval(days => greatest(1, least(p_days, 120)))))
  order by o.created_at desc limit 3000;
end $$;

-- 4) الحذف للمدير بس: أي أوردر، وبيرجع مسارات الصور عشان تتمسح من التخزين
drop function if exists public.delete_order(uuid);
create function public.delete_order(p_id uuid) returns text[]
language plpgsql security definer set search_path = '' as $$
declare p text[];
begin
  perform public.need_admin();
  select coalesce(array_agg(path), '{}') into p from public.order_shots where order_id = p_id;
  delete from public.orders where id = p_id;
  if not found then raise exception 'الأوردر ده اتمسح قبل كده'; end if;
  return p;
end $$;

create or replace function public.del_shot(p_id uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare p text;
begin
  perform public.need_admin();
  delete from public.order_shots where id = p_id returning path into p;
  if p is null then raise exception 'الصورة دي اتمسحت قبل كده'; end if;
  return p;
end $$;

drop policy if exists chats_del on storage.objects;
create policy chats_del on storage.objects for delete to authenticated
  using (bucket_id = 'chats' and public.is_admin());

revoke execute on function public.phone_key(text), public.phone_rates(text[]), public.add_ticket(uuid,text,text),
  public.set_ticket(uuid,text,text,text), public.track_orders(int), public.delete_order(uuid), public.del_shot(uuid)
  from public, anon, authenticated;
grant execute on function public.phone_key(text), public.phone_rates(text[]), public.add_ticket(uuid,text,text),
  public.set_ticket(uuid,text,text,text), public.track_orders(int), public.delete_order(uuid), public.del_shot(uuid)
  to authenticated;
