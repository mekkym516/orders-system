-- تعديل: الإلغاء قبل الشحن (حتى بعد البوليصة) بيشيل فلوس الأوردر من الموظف اللي أكده
create or replace function public.credit_on_waybill() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.payout_id is not null then return new; end if;   -- اتحاسب خلاص
  if new.code is null or new.status = 'cancelled' then
    new.commission := null;   -- البوليصة اتشالت أو العميل لغى قبل الشحن: مش أوردر مؤكد
  elsif new.commission is null and new.employee_id is not null then
    new.commission := (select e.pay from public.emp_level(new.employee_id) e);
  end if;
  return new;
end $$;
drop trigger credit_on_waybill on public.orders;
create trigger credit_on_waybill before insert or update of code, status on public.orders
  for each row execute function public.credit_on_waybill();
-- الأوردرات اللي اتلغت قبل كده ولسه متحاسبش عليها
update public.orders set commission = null where status = 'cancelled' and payout_id is null and commission is not null;
