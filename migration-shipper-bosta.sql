-- تعديل: موظف الشحن يقدر يشحن على بوسطة ويطبع البوالص ويجهز ويسلم للمندوب
create or replace function public.set_waybill(p_id uuid, p_code text) returns void
language plpgsql security definer set search_path = '' as $$
declare c text := public.clean_code(p_code);
begin
  perform public.need_ship();
  if length(c) < 4 then raise exception 'كود الشحنة ناقص'; end if;
  update public.orders set code = c, bosta_send = null, bosta_error = null,
    bosta_code = null, bosta_type = null, bosta_note = null, bosta_at = null
    where id = p_id and status in ('confirmed','shipped');
  if not found then raise exception 'لازم الأوردر يبقى متأكد الأول'; end if;
exception when unique_violation then raise exception 'الكود ده متسجل على أوردر تاني';
end $$;

create or replace function public.bosta_retry(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  update public.orders set bosta_send = null where id = p_id and code is null;
end $$;

create or replace function public.set_packed(p_ids uuid[], p_packed boolean) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  update public.orders set packed_at = case when p_packed then now() end
    where id = any(p_ids) and status = 'confirmed' and code is not null;
  get diagnostics n = row_count; return n;
end $$;

create or replace function public.hand_over(p_ids uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  update public.orders set status = 'shipped', shipped_at = now()
    where id = any(p_ids) and status = 'confirmed' and code is not null and packed_at is not null;
  get diagnostics n = row_count; return n;
end $$;

create or replace function public.edit_order(p_id uuid, p_customer text, p_phone text, p_city text, p_address text,
  p_amount numeric, p_items text, p_note text, p_bosta jsonb default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  if coalesce(trim(p_customer), '') = '' then raise exception 'اكتب اسم العميل'; end if;
  update public.orders set customer = trim(p_customer), phone = p_phone, city = p_city, address = p_address,
    amount = p_amount, items = p_items, note = p_note, bosta_addr = p_bosta, bosta_error = null
  where id = p_id and status in ('new','no_answer','postponed','confirmed','cancelled')
    and (public.is_admin() or (public.is_shipper() and status = 'confirmed') or (employee_id = auth.uid() and code is null));
  if not found then raise exception 'البوليصة اتعملت، المدير بس اللي يعدّل'; end if;
end $$;

