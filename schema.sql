-- سيستم تأكيد الأوردرات وحساب الموظفين
-- انسخ الملف كله في Supabase > SQL Editor واضغط Run مرة واحدة.

create table public.members (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  role text not null default 'employee' check (role in ('admin','employee','shipper')),
  active boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.settings (
  id int primary key default 1 check (id = 1),
  rate_window int not null default 100 check (rate_window between 10 and 1000),
  levels jsonb not null,
  ship_levels jsonb not null default '[{"name":"برونزي","min_rate":0,"min_delivered":0,"pay":5},{"name":"فضي","min_rate":80,"min_delivered":0,"pay":10},{"name":"ذهبي","min_rate":90,"min_delivered":0,"pay":20}]'   -- لفلات موظف الشحن وأسعارها
);
-- pay = فلوس الموظف على كل أوردر يتعمله بوليصة. min_rate = أقل نسبة تأكيد. بيتغيروا من شاشة اللفلات.
insert into public.settings(levels) values ('[
  {"name":"برونزي","min_rate":0,"min_delivered":0,"pay":5},
  {"name":"فضي","min_rate":80,"min_delivered":0,"pay":10},
  {"name":"ذهبي","min_rate":90,"min_delivered":0,"pay":20}
]');

create table public.shifts (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.members(id),
  started_at timestamptz not null default now(),
  ended_at timestamptz
);
create unique index one_open_shift on public.shifts(employee_id) where ended_at is null;

create table public.payouts (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.members(id),
  orders_count int not null,
  orders_sum numeric(12,2) not null,
  adjust numeric(12,2) not null default 0,
  total numeric(12,2) not null,
  note text,
  week_rate numeric(5,1),                     -- نسبة تأكيد الأسبوع ساعة الحساب
  lvl int not null default 0,                 -- لفله الأسبوع اللي بعد الحساب ده
  created_at timestamptz not null default now()
);

create table public.orders (
  id uuid primary key default gen_random_uuid(),
  order_no text not null unique,
  customer text not null,
  phone text,
  city text,
  address text,
  items text,
  missed boolean not null default false,
  ship_ready_at timestamptz,                  -- موظف الشحن داس "اشحن" فراح لصفحة التجهيز
  cancel_note text,                           -- سبب الإلغاء اللي كتبه موظف الشحن
  shipper_id uuid references public.members(id),  -- موظف الشحن اللي داس "اشحن"
  ship_commission numeric(12,2),              -- فلوس موظف الشحن، بتنزل لما العميل يستلم
  ship_payout_id uuid,                        -- اتحاسب عليها في أنهي حساب     -- جه من الطلبات المفقودة في إيزي أوردر
  ext_id text unique,                        -- رقم الأوردر الداخلي في إيزي أوردر، بيمنع التكرار
  amount numeric(12,2),
  note text,
  employee_id uuid references public.members(id),   -- فاضي = مستني موظف ياخده
  shift_id uuid references public.shifts(id),
  status text not null default 'new'
    check (status in ('new','no_answer','postponed','confirmed','cancelled','shipped','delivered','returned')),
  code text unique,
  counted boolean not null default true,      -- المرتجع ده محسوب على نسبة الموظف؟
  return_reason text,
  packed_at timestamptz,
  postponed_until date,                       -- العميل طلب يستلم في يوم معين
  bosta_addr jsonb,                           -- {city_id, city, district_id, district} من قوايم بوسطة
  bosta_send text check (bosta_send in ('sending','unknown')),
  bosta_error text,
  bosta_code int,                             -- آخر حالة بعتتها بوسطة
  bosta_type text,
  bosta_note text,
  bosta_at timestamptz,
  commission numeric(12,2),                   -- فلوس الموظف، بتتثبت أول ما الأوردر تتعمله بوليصة
  payout_id uuid references public.payouts(id),
  created_at timestamptz not null default now(),
  shipped_at timestamptz,
  resolved_at timestamptz,
  check (status = 'new' or employee_id is not null),
  check (status not in ('shipped','delivered','returned') or code is not null)
);
create index on public.orders(employee_id, resolved_at desc);
create index on public.orders(status);
create index on public.orders(created_at desc);

-- أول واحد يسجل بيبقى المدير. أي حد بعده بيستنى موافقة المدير.
create function public.on_signup() returns trigger
language plpgsql security definer set search_path = '' as $$
declare first boolean;
begin
  perform pg_advisory_xact_lock(771);
  select not exists(select 1 from public.members) into first;
  insert into public.members(id, name, role, active) values (
    new.id,
    coalesce(nullif(trim(new.raw_user_meta_data->>'name'), ''), split_part(new.email, '@', 1)),
    case when first then 'admin' else 'employee' end, first);
  return new;
end $$;
create trigger on_signup after insert on auth.users for each row execute function public.on_signup();

create function public.is_active() returns boolean
language sql stable security definer set search_path = '' as
$$ select exists(select 1 from public.members where id = auth.uid() and active) $$;

create function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as
$$ select exists(select 1 from public.members where id = auth.uid() and active and role = 'admin') $$;

-- موظف الشحن: بيشوف الأوردرات المتأكدة بس
create function public.is_shipper() returns boolean
language sql stable security definer set search_path = '' as
$$ select exists(select 1 from public.members where id = auth.uid() and active and role = 'shipper') $$;

create function public.need_ship() returns void
language plpgsql stable security definer set search_path = '' as
$$ begin if not (public.is_admin() or public.is_shipper()) then raise exception 'الخطوة دي للمدير أو موظف الشحن'; end if; end $$;

create function public.need_admin() returns void
language plpgsql stable security definer set search_path = '' as
$$ begin if not public.is_admin() then raise exception 'الخطوة دي للمدير بس'; end if; end $$;

-- الأكواد ممكن تتكتب بأرقام عربي أو بمسافات
create function public.clean_code(t text) returns text
language sql immutable set search_path = '' as
$$ select upper(regexp_replace(translate(coalesce(t,''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '[^0-9A-Za-z-]', '', 'g')) $$;

-- اللفل بيتحسب كل أسبوع لوحده. الأسبوع = من آخر مرة الموظف اتحاسب فيها.
-- أول أسبوع برونزي، وساعة الحساب نسبة تأكيد الأسبوع بتتثبت وبتحدد لفله طول الأسبوع اللي بعده.
create function public.level_of(p_rate numeric, p_count int, p_levels jsonb default null) returns int
language plpgsql stable security definer set search_path = '' as $$
declare l jsonb; i int := 0; r int := 0;
begin
  for l in select * from jsonb_array_elements(coalesce(p_levels, (select levels from public.settings where id = 1))) loop
    if i > 0 and p_rate >= (l->>'min_rate')::numeric and p_count >= (l->>'min_delivered')::int then r := i; end if;
    i := i + 1;
  end loop;
  return r;
end $$;

-- نسبة التأكيد في الأسبوع ده: اللي أكده ÷ اللي جاله واتقفل (اتأكد أو اتلغى). جاله 10 وأكد 9 = 90%
create function public.week_stat(p uuid, out rate numeric, out billed int)
language plpgsql stable security definer set search_path = '' as $$
declare since timestamptz;
begin
  select max(created_at) into since from public.payouts where employee_id = p;
  if (select role from public.members where id = p) = 'shipper' then
    -- موظف الشحن: نسبة التسليم من شحناته اللي اتقفلت الأسبوع ده
    select round(100.0 * count(*) filter (where o.status = 'delivered') / nullif(count(*), 0), 1) into rate
      from public.orders o where o.shipper_id = p and o.resolved_at > coalesce(since, '-infinity')
        and (o.status = 'delivered' or (o.status = 'returned' and o.counted));
    select count(*) into billed from public.orders o where o.shipper_id = p and o.ship_commission is not null and o.ship_payout_id is null;
    return;
  end if;
  select round(100.0 * count(*) filter (where o.status <> 'cancelled') / nullif(count(*), 0), 1) into rate
    from public.orders o where o.employee_id = p and o.created_at > coalesce(since, '-infinity')
      and o.status in ('confirmed','shipped','delivered','returned','cancelled') and not (o.missed and o.status = 'cancelled');
  select count(*) into billed from public.orders o where o.employee_id = p and o.commission is not null and o.payout_id is null;
end $$;

-- lvl/pay = لفل الأسبوع ده (متثبت من آخر حساب). rate = نسبة الأسبوع ده لحد دلوقتي، next_lvl = لفله الأسبوع الجاي لو فضل كده
create function public.emp_level(p uuid, out rate numeric, out delivered int, out lvl int, out pay numeric,
  out prev_rate numeric, out next_lvl int)
language plpgsql stable security definer set search_path = '' as $$
declare s public.settings; w record; lv jsonb;
begin
  select * into s from public.settings where id = 1;
  lv := case when (select role from public.members where id = p) = 'shipper' then s.ship_levels else s.levels end;
  select * into w from public.week_stat(p);
  rate := w.rate; delivered := w.billed;
  select x.week_rate, x.lvl into prev_rate, lvl from public.payouts x where x.employee_id = p order by x.created_at desc limit 1;
  lvl := least(greatest(coalesce(lvl, 0), 0), jsonb_array_length(lv) - 1);
  pay := (lv->lvl->>'pay')::numeric;
  next_lvl := public.level_of(rate, delivered, lv);
end $$;

-- أرقام الفريق. الموظف بيشوف ترتيب زمايله، من غير فلوسهم.
create function public.team_stats() returns table(
  id uuid, name text, role text, active boolean, open_shift timestamptz,
  waiting bigint, confirmed bigint, shipped bigint, delivered bigint, returned bigint,
  excused bigint, cancelled bigint, rate numeric, lvl int, pay numeric, billed int,
  prev_rate numeric, next_lvl int,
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
    e.rate, e.lvl, e.pay, e.delivered, e.prev_rate, e.next_lvl,
    case when not (m.id = auth.uid() or public.is_admin()) then null
      when m.role = 'shipper' then (select count(*) from public.orders x where x.shipper_id = m.id and x.ship_commission is not null and x.ship_payout_id is null)
      else count(o.id) filter (where o.commission is not null and o.payout_id is null) end,
    case when not (m.id = auth.uid() or public.is_admin()) then null
      when m.role = 'shipper' then (select coalesce(sum(x.ship_commission), 0) from public.orders x where x.shipper_id = m.id and x.ship_commission is not null and x.ship_payout_id is null)
      else coalesce(sum(o.commission) filter (where o.commission is not null and o.payout_id is null), 0) end
  from public.members m
  left join public.orders o on o.employee_id = m.id
  cross join lateral public.emp_level(m.id) e
  where public.is_active() and (m.active or public.is_admin())
  group by m.id, e.rate, e.lvl, e.pay, e.delivered, e.prev_rate, e.next_lvl
$$;

create function public.toggle_shift(p_employee uuid default null) returns void
language plpgsql security definer set search_path = '' as $$
declare e uuid := coalesce(p_employee, auth.uid());
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  if e <> auth.uid() then perform public.need_admin(); end if;
  update public.shifts set ended_at = now() where employee_id = e and ended_at is null;
  if not found then insert into public.shifts(employee_id) values (e); end if;
end $$;

create function public.add_order(p_no text, p_customer text, p_phone text, p_city text,
  p_address text, p_amount numeric, p_items text, p_note text, p_status text, p_employee uuid default null, p_bosta jsonb default null) returns void
language plpgsql security definer set search_path = '' as $$
declare e uuid := coalesce(p_employee, auth.uid()); sh uuid; n text := public.clean_code(p_no);
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  if e <> auth.uid() then perform public.need_admin(); end if;
  if n = '' or coalesce(trim(p_customer), '') = '' then raise exception 'اكتب رقم الأوردر واسم العميل'; end if;
  if p_status not in ('new','no_answer','postponed','confirmed','cancelled') then raise exception 'حالة غلط'; end if;
  select id into sh from public.shifts where employee_id = e and ended_at is null;
  if sh is null and not public.is_admin() then raise exception 'ابدأ الشفت الأول'; end if;
  insert into public.orders(order_no, customer, phone, city, address, amount, items, note, bosta_addr, status, employee_id, shift_id)
  values (n, trim(p_customer), p_phone, p_city, p_address, p_amount, p_items, p_note, p_bosta, p_status, e, sh);
exception when unique_violation then raise exception 'رقم الأوردر ده متسجل قبل كده';
end $$;

-- أوردر جاي من إيزي أوردر: بيروح لأقل موظف عنده مكالمات من اللي في الشفت، ولو مفيش حد بيستنى
create sequence public.import_no start 1001;
create function public.ingest_order(p_ext text, p_no text, p_customer text, p_phone text, p_city text,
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


create function public.queue_count() returns int
language sql stable security definer set search_path = '' as
$$ select case when public.is_active() then (select count(*)::int from public.orders where employee_id is null) end $$;

-- الموظف بياخد الأقدم، مش بينقي
create function public.take_next() returns void
language plpgsql security definer set search_path = '' as $$
declare sh uuid;
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  select id into sh from public.shifts where employee_id = auth.uid() and ended_at is null;
  if sh is null then raise exception 'ابدأ الشفت الأول'; end if;
  update public.orders set employee_id = auth.uid(), shift_id = sh where id = (
    select id from public.orders where employee_id is null order by created_at limit 1 for update skip locked);
  if not found then raise exception 'مفيش أوردرات مستنية'; end if;
end $$;

create function public.assign_order(p_id uuid, p_employee uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  if not exists(select 1 from public.members where id = p_employee and active) then raise exception 'الموظف ده حسابه واقف'; end if;
  update public.orders set employee_id = p_employee,
    shift_id = (select id from public.shifts where employee_id = p_employee and ended_at is null)
  where id = p_id and status in ('new','no_answer','postponed');
  if not found then raise exception 'الأوردر ده اتكلم خلاص، مينفعش يتنقل'; end if;
end $$;

create function public.call_result(p_id uuid, p_status text, p_until date default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_active() then raise exception 'حسابك لسه متفعلش'; end if;
  if p_status not in ('new','no_answer','postponed','confirmed','cancelled') then raise exception 'حالة غلط'; end if;
  if p_status = 'postponed' and p_until is null then raise exception 'اختار اليوم اللي العميل عايز يستلم فيه'; end if;
  update public.orders set status = p_status, packed_at = case when p_status = 'confirmed' then packed_at end,
    postponed_until = case when p_status = 'postponed' then p_until end
    where id = p_id and employee_id is not null and (employee_id = auth.uid() or public.is_admin())
      and status in ('new','no_answer','postponed','confirmed','cancelled');
  if not found then raise exception 'الأوردر ده اتشحن خلاص أو مش بتاعك'; end if;
end $$;

-- تعديل بيانات العميل قبل الشحن. بعد ما البوليصة تتعمل، المدير بس
create function public.edit_order(p_id uuid, p_customer text, p_phone text, p_city text, p_address text,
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

-- التجهيز: بوليصة (كود) > اتجهز > المندوب استلم (ساعتها بس الأوردر يبقى "اتشحن")
create function public.set_waybill(p_id uuid, p_code text) returns void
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

create function public.clear_waybill(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  update public.orders set code = null, packed_at = null, bosta_code = null, bosta_type = null,
    bosta_note = null, bosta_at = null
    where id = p_id and status in ('new','no_answer','postponed','confirmed','cancelled');
  if not found then raise exception 'الأوردر ده المندوب استلمه خلاص'; end if;
end $$;

-- ربط بوسطة: الـ Edge Function بس اللي بتنادي التلاتة دول
create function public.bosta_claim(p_ids uuid[]) returns setof public.orders
language sql security definer set search_path = '' as $$
  update public.orders set bosta_send = 'sending', bosta_error = null
  where id = any(p_ids) and status = 'confirmed' and code is null and bosta_send is null
    and bosta_addr->>'district_id' is not null
  returning * $$;

create function public.bosta_done(p_id uuid, p_code text, p_error text, p_unknown boolean) returns void
language sql security definer set search_path = '' as $$
  update public.orders set code = coalesce(nullif(public.clean_code(p_code), ''), code), bosta_error = p_error,
    bosta_send = case when p_unknown then 'unknown' end
  where id = p_id and bosta_send = 'sending' $$;

create function public.bosta_event(p_code text, p_state int, p_type text, p_note text, p_at timestamptz) returns void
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

-- المدير أو موظف الشحن راجع بوسطة ولقى إن الشحنة متعملتش
create function public.bosta_retry(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  update public.orders set bosta_send = null where id = p_id and code is null;
end $$;

create function public.set_packed(p_ids uuid[], p_packed boolean) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  update public.orders set packed_at = case when p_packed then now() end
    where id = any(p_ids) and status = 'confirmed' and code is not null;
  get diagnostics n = row_count; return n;
end $$;

create function public.hand_over(p_ids uuid[]) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  update public.orders set status = 'shipped', shipped_at = now()
    where id = any(p_ids) and status = 'confirmed' and code is not null and packed_at is not null;
  get diagnostics n = row_count; return n;
end $$;

create function public.undo_hand_over(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  update public.orders set status = 'confirmed', shipped_at = null where id = p_id and status = 'shipped';
  if not found then raise exception 'الأوردر ده مش في الطريق'; end if;
end $$;

-- المدير بس اللي بيأكد التسليم أو المرتجع بالكود
create function public.resolve_codes(p_codes text[], p_result text, p_reason text default null, p_counted boolean default true)
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform public.need_ship();
  if p_result not in ('delivered','returned') then raise exception 'حالة غلط'; end if;
  update public.orders o set
    status = p_result, resolved_at = now(),
    counted = case when p_result = 'returned' then p_counted else true end,
    return_reason = case when p_result = 'returned' then p_reason end
  where o.status = 'shipped' and o.code in (select public.clean_code(x) from unnest(p_codes) x);
  get diagnostics n = row_count;
  return n;
end $$;

create function public.undo_resolve(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  update public.orders set status = 'shipped', resolved_at = null,
    return_reason = null, counted = true
  where id = p_id and status in ('delivered','returned');
  if not found then raise exception 'الأوردر ده مش متأكد تسليمه'; end if;
end $$;

create function public.delete_order(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  delete from public.orders where id = p_id and code is null and bosta_send is null and status in ('new','no_answer','postponed','confirmed','cancelled');
  if not found then raise exception 'مينفعش تمسح أوردر ليه بوليصة'; end if;
end $$;

-- p_expected: المبلغ اللي المدير شايفه قدامه، عشان لو اتغير في نفس اللحظة ميدفعش رقم غلط
create function public.pay_employee(p_employee uuid, p_expected numeric, p_adjust numeric default 0, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare c int; s numeric; pid uuid; w record; shp boolean; lv jsonb;
begin
  perform public.need_admin();
  perform 1 from public.members where id = p_employee for update;
  shp := (select role from public.members where id = p_employee) = 'shipper';
  lv := (select case when shp then ship_levels else levels end from public.settings where id = 1);
  if shp then
    perform 1 from public.orders where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null for update;
    select count(*), coalesce(sum(ship_commission), 0) into c, s from public.orders
      where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null;
  else
    perform 1 from public.orders where employee_id = p_employee and commission is not null and payout_id is null for update;
    select count(*), coalesce(sum(commission), 0) into c, s from public.orders
      where employee_id = p_employee and commission is not null and payout_id is null;
  end if;
  if s <> p_expected then raise exception 'الحساب اتغير، راجع الرقم الجديد'; end if;
  if c = 0 and coalesce(p_adjust, 0) = 0 then raise exception 'مفيش حاجة تتحاسب عليها'; end if;
  if s + coalesce(p_adjust, 0) < 0 then raise exception 'الخصم أكبر من الحساب'; end if;
  select * into w from public.week_stat(p_employee);
  insert into public.payouts(employee_id, orders_count, orders_sum, adjust, total, note, week_rate, lvl)
    values (p_employee, c, s, coalesce(p_adjust, 0), s + coalesce(p_adjust, 0), p_note, w.rate, public.level_of(w.rate, w.billed, lv))
    returning id into pid;
  if shp then
    update public.orders set ship_payout_id = pid
      where shipper_id = p_employee and ship_commission is not null and ship_payout_id is null;
  else
    update public.orders set payout_id = pid
      where employee_id = p_employee and commission is not null and payout_id is null;
  end if;
end $$;

create function public.set_member(p_id uuid, p_active boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  if p_id = auth.uid() then raise exception 'مينفعش توقف حسابك'; end if;
  update public.members set active = p_active where id = p_id;
end $$;

create function public.save_levels(p_levels jsonb, p_window int) returns void
language plpgsql security definer set search_path = '' as $$
declare l jsonb;
begin
  perform public.need_admin();
  if jsonb_typeof(p_levels) <> 'array' or jsonb_array_length(p_levels) < 1 then raise exception 'لازم لفل واحد على الأقل'; end if;
  for l in select * from jsonb_array_elements(p_levels) loop
    if coalesce(trim(l->>'name'), '') = '' or coalesce((l->>'pay')::numeric, -1) < 0
      or coalesce((l->>'min_rate')::numeric, -1) not between 0 and 100
      or coalesce((l->>'min_delivered')::int, -1) < 0 then raise exception 'راجع أرقام اللفلات'; end if;
  end loop;
  update public.settings set levels = p_levels, rate_window = p_window where id = 1;
end $$;

-- لفلات موظف الشحن: نسبة التسليم وسعر الشحنة اللي اتسلمت
create function public.save_ship_levels(p_levels jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare l jsonb;
begin
  perform public.need_admin();
  if jsonb_typeof(p_levels) <> 'array' or jsonb_array_length(p_levels) < 1 then raise exception 'لازم لفل واحد على الأقل'; end if;
  for l in select * from jsonb_array_elements(p_levels) loop
    if coalesce(trim(l->>'name'), '') = '' or coalesce((l->>'pay')::numeric, -1) < 0
      or coalesce((l->>'min_rate')::numeric, -1) not between 0 and 100
      or coalesce((l->>'min_delivered')::int, -1) < 0 then raise exception 'راجع أرقام اللفلات'; end if;
  end loop;
  update public.settings set ship_levels = p_levels where id = 1;
end $$;

-- سكرينات محادثات الواتساب مع العميل
create table public.order_shots (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  path text not null unique,
  by uuid references public.members(id),
  created_at timestamptz not null default now()
);
create index on public.order_shots(order_id);

create function public.ship_visible(p_status text, p_resolved timestamptz) returns boolean
language sql stable security definer set search_path = '' as
$$ select public.is_shipper() and (p_status in ('confirmed','shipped') or p_resolved > now() - interval '3 days') $$;

create function public.can_see_order(p uuid) returns boolean
language sql stable security definer set search_path = '' as
$$ select public.is_admin() or exists(select 1 from public.orders o where o.id = p and
  ((o.employee_id = auth.uid() and public.is_active()) or public.ship_visible(o.status, o.resolved_at))) $$;

-- زراير موظف الشحن: يتم الشحن، إلغاء، تأجيل (واستلم بتستخدم resolve_codes)
create function public.ship_now(p_id uuid, p_code text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare c text := nullif(public.clean_code(p_code), '');
begin
  perform public.need_ship();
  if c is not null and length(c) < 4 then raise exception 'كود الشحنة ناقص'; end if;
  update public.orders set code = coalesce(c, code), packed_at = coalesce(packed_at, now()),
    status = 'shipped', shipped_at = now(), postponed_until = null
  where id = p_id and status = 'confirmed' and coalesce(c, code) is not null;
  if not found then raise exception 'اكتب كود بوسطة الأول، أو الأوردر اتغيرت حالته'; end if;
exception when unique_violation then raise exception 'الكود ده متسجل على أوردر تاني';
end $$;

create function public.ship_hold(p_id uuid, p_until date) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  if p_until is null then raise exception 'اختار اليوم'; end if;
  update public.orders set postponed_until = p_until where id = p_id and status in ('confirmed','shipped');
  if not found then raise exception 'الأوردر ده اتغيرت حالته'; end if;
end $$;

-- قبل الشحن بيبقى "لغى قبل الشحن"، وبعده بيبقى إلغاء بعد الشحن ويتحسب على الموظف
-- اشحن: الأوردر بيروح لصفحة التجهيز، والبوليصة بتتعمل من هناك
create function public.ship_ready(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_ship();
  update public.orders set ship_ready_at = now(), postponed_until = null,
    shipper_id = case when public.is_shipper() then auth.uid() end
  where id = p_id and status = 'confirmed' and ship_ready_at is null;
  if not found then raise exception 'الأوردر ده اتغيرت حالته'; end if;
end $$;

-- الإلغاء لازم يتكتب سببه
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

create function public.set_role(p_id uuid, p_role text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.need_admin();
  if p_role not in ('employee','shipper') then raise exception 'نوع غلط'; end if;
  if p_id = auth.uid() then raise exception 'مينفعش تغير نوع حسابك'; end if;
  update public.members set role = p_role where id = p_id and role <> 'admin';
end $$;

create function public.folder_order(p_name text) returns uuid
language sql immutable set search_path = '' as
$$ select case when split_part(p_name, '/', 1) ~ '^[0-9a-f-]{36}$' then split_part(p_name, '/', 1)::uuid end $$;

create function public.add_shot(p_order uuid, p_path text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.can_see_order(p_order) then raise exception 'الأوردر ده مش بتاعك'; end if;
  if public.folder_order(p_path) is distinct from p_order then raise exception 'مسار الصورة غلط'; end if;
  if (select count(*) from public.order_shots where order_id = p_order) >= 20 then raise exception 'الأوردر ده عليه 20 صورة خلاص'; end if;
  insert into public.order_shots(order_id, path, by) values (p_order, p_path, auth.uid());
end $$;

-- بيرجع مسار الصورة عشان تتمسح من التخزين
create function public.del_shot(p_id uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare p text;
begin
  delete from public.order_shots where id = p_id and (public.is_admin() or (by = auth.uid() and public.is_active()))
    returning path into p;
  if p is null then raise exception 'مش هتقدر تمسح الصورة دي'; end if;
  return p;
end $$;

-- مكان تخزين الصور (خاص، محدش يشوفه غير اللي يشوف الأوردر)
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('chats', 'chats', false, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
create policy chats_read on storage.objects for select to authenticated
  using (bucket_id = 'chats' and public.can_see_order(public.folder_order(name)));
create policy chats_add on storage.objects for insert to authenticated
  with check (bucket_id = 'chats' and public.can_see_order(public.folder_order(name)));
create policy chats_del on storage.objects for delete to authenticated
  using (bucket_id = 'chats' and (public.is_admin() or owner_id = (select auth.uid())::text));

-- فلوس الموظف بتنزل أول ما الأوردر تتعمله بوليصة (كود بوسطة)، للموظف اللي أكده
create function public.credit_on_waybill() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  -- أي أوردر اتعمله بوليصة بقى في التجهيز، واللي رجع للمكالمات من غير بوليصة بيطلع منه
  if new.code is not null and new.ship_ready_at is null then new.ship_ready_at := now();
  elsif new.code is null and new.status in ('new','no_answer','postponed','cancelled') then new.ship_ready_at := null; end if;
  -- موظف الشحن بياخد فلوسه لما العميل يستلم
  if new.ship_payout_id is null then
    if new.status = 'delivered' and new.shipper_id is not null then
      if new.ship_commission is null then new.ship_commission := (select e.pay from public.emp_level(new.shipper_id) e); end if;
    else new.ship_commission := null; end if;
  end if;
  if new.payout_id is not null then return new; end if;   -- اتحاسب خلاص
  if new.code is null or new.status = 'cancelled' then
    new.commission := null;   -- البوليصة اتشالت أو العميل لغى قبل الشحن: مش أوردر مؤكد
  elsif new.commission is null and new.employee_id is not null then
    new.commission := (select e.pay from public.emp_level(new.employee_id) e);
  end if;
  return new;
end $$;
create trigger credit_on_waybill before insert or update of code, status on public.orders
  for each row execute function public.credit_on_waybill();

-- الصلاحيات: القراية بس من الجداول، وأي تعديل من خلال الدوال اللي فوق
alter table public.members  enable row level security;
alter table public.settings enable row level security;
alter table public.shifts   enable row level security;
alter table public.payouts  enable row level security;
alter table public.orders   enable row level security;
alter table public.order_shots enable row level security;

create policy r on public.members  for select to authenticated using (id = auth.uid() or public.is_admin());
create policy r on public.settings for select to authenticated using (public.is_active());
create policy r on public.shifts   for select to authenticated using (public.is_admin() or (employee_id = auth.uid() and public.is_active()));
create policy r on public.payouts  for select to authenticated using (public.is_admin() or (employee_id = auth.uid() and public.is_active()));
create policy r on public.order_shots for select to authenticated using (public.can_see_order(order_id));
create policy r on public.orders   for select to authenticated using (public.is_admin() or (employee_id = auth.uid() and public.is_active()) or public.ship_visible(status, resolved_at) or (shipper_id = auth.uid() and public.is_active()));

revoke all on public.members, public.settings, public.shifts, public.payouts, public.orders, public.order_shots from anon, authenticated;
grant select on public.members, public.settings, public.shifts, public.payouts, public.orders, public.order_shots to authenticated;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.is_active(), public.is_admin(), public.team_stats(), public.toggle_shift(uuid),
  public.add_order(text,text,text,text,text,numeric,text,text,text,uuid,jsonb), public.call_result(uuid,text,date),
  public.bosta_retry(uuid), public.edit_order(uuid,text,text,text,text,numeric,text,text,jsonb), public.set_waybill(uuid,text), public.clear_waybill(uuid),
  public.set_packed(uuid[],boolean), public.hand_over(uuid[]), public.undo_hand_over(uuid), public.resolve_codes(text[],text,text,boolean), public.undo_resolve(uuid),
  public.delete_order(uuid), public.pay_employee(uuid,numeric,numeric,text), public.set_member(uuid,boolean),
  public.save_levels(jsonb,int), public.save_ship_levels(jsonb), public.can_see_order(uuid), public.is_shipper(), public.ship_visible(text,timestamptz), public.ship_now(uuid,text), public.ship_hold(uuid,date), public.ship_cancel(uuid,text), public.ship_ready(uuid), public.set_role(uuid,text), public.folder_order(text), public.add_shot(uuid,text), public.del_shot(uuid), public.queue_count(), public.take_next(), public.assign_order(uuid,uuid)
to authenticated;
grant execute on function public.import_missed(jsonb) to authenticated;
grant execute on function public.ingest_order(text,text,text,text,text,text,numeric,text) to service_role;
grant execute on function public.bosta_claim(uuid[]), public.bosta_done(uuid,text,text,boolean),
  public.bosta_event(text,int,text,text,timestamptz), public.is_admin(), public.is_active() to service_role;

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
create trigger push_notify after insert or update of status, employee_id on public.orders
  for each row execute function public.push_notify();

revoke execute on function public.save_push(text,text,text), public.del_push(text), public.push_conf_get(), public.push_set_vapid(jsonb),
  public.push_drop(text), public.push_targets(uuid,text), public.push_notify() from public, anon, authenticated;
grant execute on function public.save_push(text,text,text), public.del_push(text) to authenticated;
grant execute on function public.push_conf_get(), public.push_set_vapid(jsonb), public.push_drop(text), public.push_targets(uuid,text) to service_role;


-- ===== التذاكر والمتابعة ونسبة استلام العميل (migration-tickets-track.sql) =====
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
