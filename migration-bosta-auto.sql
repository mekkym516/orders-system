-- تعديل: الاستلام والمرتجع من بوسطة بيتسجلوا لوحدهم
create or replace function public.bosta_event(p_code text, p_state int, p_type text, p_note text, p_at timestamptz) returns void
language plpgsql security definer set search_path = '' as $$
declare c text := public.clean_code(p_code); back boolean := p_state = 46 or (p_state = 45 and coalesce(p_type, '') = 'RTO');
begin
  update public.orders set bosta_code = p_state, bosta_type = p_type, bosta_note = p_note, bosta_at = p_at,
    -- بوسطة خدت الشحنة فعلاً، حتى لو المدير نسي يدوس "المندوب استلم"
    shipped_at = case when status = 'confirmed' and p_state in (21,24,30,41,45,46,47) then now() else shipped_at end,
    status = case when status = 'confirmed' and p_state in (21,24,30,41,45,46,47) then 'shipped' else status end
  where code = c and (bosta_at is null or bosta_at <= p_at);
  if not found then return; end if;
  -- الاستلام والمرتجع بيتسجلوا لوحدهم عشان نسبة الموظف ولفله يتحدثوا على طول
  update public.orders set status = case when back then 'returned' else 'delivered' end, resolved_at = now(),
    counted = true, return_reason = case when back then 'رجعت من بوسطة' || coalesce('، ' || nullif(p_note, ''), '') end
  where code = c and status = 'shipped' and (back or (p_state = 45 and coalesce(p_type, '') <> 'RTO'));
end $$;

