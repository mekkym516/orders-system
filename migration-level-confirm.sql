-- تعديل: اللفل بنسبة التأكيد (برونزي أقل من 80% = 5 ج، فضي 80% = 10 ج، ذهبي 90% = 20 ج)
-- لفل الموظف وسعر الأوردر بتاعه
create or replace function public.emp_level(p uuid, out rate numeric, out delivered int, out lvl int, out pay numeric)
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; l jsonb; i int := 0;
begin
  select * into s from public.settings where id = 1;
  -- نسبة التأكيد: اللي أكده ÷ اللي جاله واتقفل (اتأكد أو اتلغى). جاله 10 وأكد 9 = 90%
  select round(100.0 * count(*) filter (where x.status <> 'cancelled') / nullif(count(*), 0), 1) into rate
    from (select o.status from public.orders o
          where o.employee_id = p and o.status in ('confirmed','shipped','delivered','returned','cancelled')
          order by o.created_at desc, o.id limit s.rate_window) x;
  -- العدد = البواليص اللي اتعملت لأوردراته (زي الفلوس بالظبط)
  select count(*) into delivered from public.orders o where o.employee_id = p and o.commission is not null;
  lvl := 0; pay := (s.levels->0->>'pay')::numeric;
  for l in select * from jsonb_array_elements(s.levels) loop
    if i > 0 and rate >= (l->>'min_rate')::numeric and delivered >= (l->>'min_delivered')::int then
      lvl := i; pay := (l->>'pay')::numeric;
    end if;
    i := i + 1;
  end loop;
end $$;

update public.settings set levels = '[
  {"name":"برونزي","min_rate":0,"min_delivered":0,"pay":5},
  {"name":"فضي","min_rate":80,"min_delivered":0,"pay":10},
  {"name":"ذهبي","min_rate":90,"min_delivered":0,"pay":20}
]' where id = 1;
