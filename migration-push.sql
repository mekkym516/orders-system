-- تعديل: إشعارات الموبايل والشاشة مقفولة

-- ===== إشعارات الموبايل والشاشة مقفولة (Web Push) =====
-- الداتابيز بتنادي function اسمها push أول ما أوردر يوصل أو يتأكد، وهي اللي بتبعت للموبايلات.
do $$ begin create extension if not exists pg_net with schema extensions; exception when others then null; end $$;

create table public.push_subs (
  endpoint text primary key,                  -- عنوان الموبايل عند جوجل/أبل
  member_id uuid not null references public.members(id) on delete cascade,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create table public.push_conf (
  id int primary key default 1 check (id = 1),
  vapid jsonb,                                -- مفتاح الإشعارات، بيتعمل لوحده أول مرة
  hook text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  url text                                    -- رابط function push في مشروعك
);
insert into public.push_conf(id, url) values (1, 'https://uyfpbixvykwnnpzbeqor.supabase.co/functions/v1/push');
alter table public.push_subs enable row level security;
alter table public.push_conf enable row level security;
revoke all on public.push_subs, public.push_conf from anon, authenticated;

-- الموبايل ده يوصله إشعارات الحساب اللي داخل بيه دلوقتي
create function public.save_push(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  if coalesce(p_endpoint, '') !~ '^https://' or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then raise exception 'بيانات الإشعارات ناقصة'; end if;
  insert into public.push_subs(endpoint, member_id, p256dh, auth) values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update set member_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();
end $$;

create function public.del_push(p_endpoint text) returns void
language sql security definer set search_path = '' as
$$ delete from public.push_subs where endpoint = p_endpoint and member_id = auth.uid() $$;

-- دول للـ function بس
create function public.push_conf_get() returns public.push_conf
language sql stable security definer set search_path = '' as $$ select * from public.push_conf where id = 1 $$;

create function public.push_set_vapid(p jsonb) returns jsonb
language sql security definer set search_path = '' as
$$ update public.push_conf set vapid = coalesce(vapid, p) where id = 1 returning vapid $$;

create function public.push_drop(p_endpoint text) returns void
language sql security definer set search_path = '' as $$ delete from public.push_subs where endpoint = p_endpoint $$;

-- مين ياخد الإشعار: أوردر جديد = المدير والموظف بتاعه، اتحول لموظف = الموظف، اتأكد = موظفين الشحن
create function public.push_targets(p_order uuid, p_kind text)
returns table(endpoint text, p256dh text, auth text, title text, body text)
language sql stable security definer set search_path = '' as $$
  select s.endpoint, s.p256dh, s.auth,
    case when m.role = 'admin' then 'أوردر جديد وصل' when m.role = 'shipper' then 'أوردر جاهز للشحن' else 'جالك أوردر جديد' end,
    concat_ws(' · ', o.customer, trim_scale(o.amount)::text || ' ج', o.city)
  from public.orders o
  join public.members m on m.active and (
    (p_kind = 'new' and (m.role = 'admin' or m.id = o.employee_id)) or
    (p_kind = 'assigned' and m.id = o.employee_id) or
    (p_kind = 'confirmed' and m.role = 'shipper'))
  join public.push_subs s on s.member_id = m.id
  where o.id = p_order
$$;

create function public.push_notify() returns trigger
language plpgsql security definer set search_path = '' as $$
declare k text; c public.push_conf;
begin
  k := case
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
create trigger push_notify after insert or update of status, employee_id on public.orders
  for each row execute function public.push_notify();

revoke execute on function public.save_push(text,text,text), public.del_push(text), public.push_conf_get(), public.push_set_vapid(jsonb),
  public.push_drop(text), public.push_targets(uuid,text), public.push_notify() from public, anon, authenticated;
grant execute on function public.save_push(text,text,text), public.del_push(text) to authenticated;
grant execute on function public.push_conf_get(), public.push_set_vapid(jsonb), public.push_drop(text), public.push_targets(uuid,text) to service_role;
