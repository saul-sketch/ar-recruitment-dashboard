-- 26-dec-2026: single place for "approved / gave a start date" people.
-- Additive only: existing rows and the 45-day view keep working as before.
begin;
alter table public.ar_new_hire_lifecycle
  add column if not exists phone text,
  add column if not exists contact_id text,
  add column if not exists seguimiento jsonb not null default '[]'::jsonb;
alter table public.ar_new_hire_lifecycle alter column hire_date drop not null;
alter table public.ar_new_hire_lifecycle drop constraint if exists ar_new_hire_lifecycle_status_check;
alter table public.ar_new_hire_lifecycle add constraint ar_new_hire_lifecycle_status_check
  check (status = any (array['por_empezar','no_empezo','active','abandoned','completed_45d']));
alter table public.ar_new_hire_lifecycle drop constraint if exists ar_new_hire_lifecycle_fecha_check;
alter table public.ar_new_hire_lifecycle add constraint ar_new_hire_lifecycle_fecha_check
  check (hire_date is not null or status in ('por_empezar','no_empezo'));

alter table public.ar_interview_scorecards
  add column if not exists decision text,
  add column if not exists start_date date;
alter table public.ar_interview_scorecards drop constraint if exists ar_interview_scorecards_decision_check;
alter table public.ar_interview_scorecards add constraint ar_interview_scorecards_decision_check
  check (decision is null or decision in ('empieza','sin_fecha','por_decidir','no'));

-- When a manager says "starts on X" in the interview form, the person lands in the list by itself.
create or replace function public.ar_scorecard_a_ingreso() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
declare v_tel text := right(regexp_replace(coalesce(substring(new.notes from '^☎ ([^\n]*)'), ''), '\D', '', 'g'), 10);
        v_id uuid; v_seg jsonb;
begin
  if new.decision is null or new.decision not in ('empieza','sin_fecha') then return new; end if;
  if v_tel !~ '^[2-9]\d{9}$' then v_tel := null; end if;
  v_seg := jsonb_build_array(jsonb_build_object('at', now(), 'by', new.interviewer, 'txt',
    case when new.decision = 'empieza' then 'Aprobado en la entrevista. Empieza el ' || to_char(new.start_date, 'DD/MM/YYYY')
         else 'Aprobado en la entrevista, falta la fecha de inicio' end));
  if v_tel is not null then
    select id into v_id from ar_new_hire_lifecycle where phone = v_tel and status in ('por_empezar','no_empezo') order by created_at desc limit 1;
  end if;
  if v_id is not null then
    update ar_new_hire_lifecycle set status = 'por_empezar', scorecard_id = new.id, location = new.location,
      hire_date = coalesce(new.start_date, hire_date), hiring_manager = new.interviewer,
      seguimiento = seguimiento || v_seg, updated_at = now(), updated_by = new.interviewer where id = v_id;
  else
    insert into ar_new_hire_lifecycle (scorecard_id, candidate_name, location, hire_date, hiring_manager, status, phone, seguimiento, created_by, updated_by)
    values (new.id, new.candidate_name, new.location, new.start_date, new.interviewer, 'por_empezar', v_tel, v_seg, new.interviewer, new.interviewer);
  end if;
  return new;
exception when others then
  raise warning 'ar_scorecard_a_ingreso: %', sqlerrm; -- never block the manager's evaluation
  return new;
end $f$;
drop trigger if exists ar_scorecard_a_ingreso on public.ar_interview_scorecards;
create trigger ar_scorecard_a_ingreso after insert on public.ar_interview_scorecards
  for each row execute function public.ar_scorecard_a_ingreso();
revoke all on function public.ar_scorecard_a_ingreso() from public, anon, authenticated;
notify pgrst, 'reload schema';
commit;
