-- تعديل: قاعدة "العميل مردش"
-- قبل الشحن: 3 محاولات من 12 لـ 2 وبينهم نص ساعة، ويستنى يومين من أول محاولة، وبعدها يرجع إلغاء لموظف التأكيد لوحده.
-- في الطريق: 5 محاولات من 10 لـ 5 وبينهم ساعة، ومش بيتلغي لوحده.
alter table public.orders add column if not exists calls jsonb not null default '[]';

-- المحاولات اللي مردش فيها من آخر مرة رد (أو من ساعة ما الشحنة خرجت)
create or replace function public.no_answers(p_calls jsonb, p_phase text) returns table(n int, first_at timestamptz, last_at timestamptz)
language sql immutable set search_path = '' as $$
  with c as (select (x->>'at')::timestamptz as at, (x->>'ok')::boolean as ok from jsonb_array_elements(p_calls) x where x->>'phase' = p_phase)
  select count(*)::int, min(at), max(at) from c where not ok and at > coalesce((select max(at) from c where ok), '-infinity') $$;

create or replace function public.log_call(p_id uuid, p_ok boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare o public.orders; ph text; c record; t time := (now() at time zone 'Africa/Cairo')::time; a time; b time; mx int; gap interval;
begin
  perform public.need_ship();
  select * into o from public.orders where id = p_id for update;
  ph := case o.status when 'confirmed' then 'pre' when 'shipped' then 'way' end;
  if ph is null then raise exception 'الأوردر ده اتغيرت حالته'; end if;
  if not p_ok then
    if ph = 'pre' then a := '12:00'; b := '14:00'; mx := 3; gap := '30 minutes'; else a := '10:00'; b := '17:00'; mx := 5; gap := '1 hour'; end if;
    select * into c from public.no_answers(o.calls, ph);
    if c.n >= mx then raise exception 'كملت % محاولات خلاص', mx; end if;
    if t < a or t > b then raise exception '%', case ph when 'pre' then 'المحاولات من الساعة 12 لـ 2 بس' else 'المحاولات من الساعة 10 لـ 5 بس' end; end if;
    if c.last_at > now() - gap then raise exception 'استنى شوية، كلمه تاني الساعة %', to_char((c.last_at + gap) at time zone 'Africa/Cairo', 'FMHH12:MI'); end if;
  end if;
  update public.orders set calls = calls || jsonb_build_array(jsonb_build_object('at', now(), 'by', auth.uid(), 'phase', ph, 'ok', p_ok)) where id = p_id;
end $$;

-- اللي كمل 3 محاولات وعدّى عليه يومين بيرجع إلغاء. السيستم بينادي دي لوحده لما موظف الشحن أو المدير يفتحه
create or replace function public.sweep_no_answer() returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  update public.orders o set status = 'cancelled', packed_at = null, postponed_until = null, counted = true,
    cancel_note = 'العميل مردش على الشحن 3 مرات في يومين'
  where o.status = 'confirmed' and o.code is null and o.bosta_send is null and o.calls <> '[]'
    and (o.postponed_until is null or o.postponed_until <= (now() at time zone 'Africa/Cairo')::date)
    and exists (select 1 from public.no_answers(o.calls, 'pre') c where c.n >= 3 and c.first_at <= now() - interval '2 days');
  get diagnostics n = row_count; return n;
end $$;
-- لو الأوردر رجع اتأكد من جديد، العدّاد يبدأ من الأول
create or replace function public.calls_reset() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.calls <> '[]' then new.calls := new.calls || jsonb_build_array(jsonb_build_object('at', now(), 'phase', 'pre', 'ok', true, 'reset', true)); end if;
  return new;
end $$;
drop trigger if exists calls_reset on public.orders;
create trigger calls_reset before update of status on public.orders for each row
  when (new.status = 'confirmed' and old.status <> 'confirmed') execute function public.calls_reset();
revoke all on function public.log_call(uuid,boolean), public.sweep_no_answer(), public.no_answers(jsonb,text), public.calls_reset() from public, anon, authenticated;
grant execute on function public.log_call(uuid,boolean), public.sweep_no_answer() to authenticated;
