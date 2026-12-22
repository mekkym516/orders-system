-- تعديل: اشحن بيروح للتجهيز، وسبب الإلغاء

alter table public.orders add column if not exists ship_ready_at timestamptz, add column if not exists cancel_note text;

update public.orders set ship_ready_at = now() where status = 'confirmed' and code is not null and ship_ready_at is null;

create function public.ship_ready(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  update public.orders set ship_ready_at = now(), postponed_until = null
  where id = p_id and status = 'confirmed' and ship_ready_at is null;
  if not found then raise exception 'الأوردر ده اتغيرت حالته'; end if;
end $$;

drop function if exists public.ship_cancel(uuid);

create function public.ship_cancel(p_id uuid, p_reason text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  if length(trim(coalesce(p_reason, ''))) < 3 then raise exception 'اكتب سبب الإلغاء'; end if;
  update public.orders set
    status = case when status = 'confirmed' then 'cancelled' else 'returned' end,
    packed_at = null, postponed_until = null, cancel_note = left(trim(p_reason), 300),
    resolved_at = case when status = 'shipped' then now() end,
    return_reason = case when status = 'shipped' then 'العميل لغى بعد الشحن' end, counted = true
  where id = p_id and status in ('confirmed','shipped');
  if not found then raise exception 'الأوردر ده اتغيرت حالته'; end if;
end $$;

create or replace function public.credit_on_waybill() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- أي أوردر اتعمله بوليصة بقى في التجهيز، واللي رجع للمكالمات من غير بوليصة بيطلع منه
  if new.code is not null and new.ship_ready_at is null then new.ship_ready_at := now();
  elsif new.code is null and new.status in ('new','no_answer','postponed','cancelled') then new.ship_ready_at := null; end if;
  if new.payout_id is not null then return new; end if;   -- اتحاسب خلاص
  if new.code is null or new.status = 'cancelled' then
    new.commission := null;   -- البوليصة اتشالت أو العميل لغى قبل الشحن: مش أوردر مؤكد
  elsif new.commission is null and new.employee_id is not null then
    new.commission := (select e.pay from public.emp_level(new.employee_id) e);
  end if;
  return new;
end $$;

revoke execute on function public.ship_ready(uuid), public.ship_cancel(uuid,text) from public, anon;
grant execute on function public.ship_ready(uuid), public.ship_cancel(uuid,text) to authenticated;
