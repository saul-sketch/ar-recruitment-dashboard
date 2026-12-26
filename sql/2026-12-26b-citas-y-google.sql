-- 26-dec-2026 (b): calendar appointments in the recruitment dashboard, Google sign-in for the recruiter,
-- and an explicit "did the candidate say they will start?" answer in the interview form.
begin;

-- 1) Appointments, mirrored from the CRM calendar every few minutes by the ar-careers server.
create table if not exists public.ar_recruit_citas (
  id text primary key,
  contact_id text,
  nombre text,
  phone text,
  location text,
  manager text,
  modalidad text,
  inicio timestamptz not null,
  estado text,
  creada timestamptz,
  marcado text check (marcado in ('vino','no_vino')),
  marcado_por text,
  marcado_at timestamptz,
  en_crm boolean not null default true,
  updated_at timestamptz not null default now()
);
create index if not exists ar_recruit_citas_inicio on public.ar_recruit_citas (inicio);
alter table public.ar_recruit_citas enable row level security;
revoke all on public.ar_recruit_citas from anon, authenticated;
grant select on public.ar_recruit_citas to anon;
drop policy if exists citas_lee on public.ar_recruit_citas;
create policy citas_lee on public.ar_recruit_citas for select to anon using (ar_ses_ok());

-- Marking attendance goes through a function: it can only change the mark, and records who did it.
create or replace function public.ar_cita_marcar(p_id text, p_marca text) returns public.ar_recruit_citas
language plpgsql security definer set search_path to 'public' as $f$
declare v_quien text; v public.ar_recruit_citas;
begin
  select nombre into v_quien from ar_sesiones
   where token = nullif(btrim(coalesce(current_setting('request.headers', true)::json->>'x-ar-ses', '')), '')
     and coalesce(vence_at, creado_at + interval '120 days') > now();
  if not found then raise exception 'sesion vencida'; end if;
  if p_marca not in ('vino','no_vino') then raise exception 'marca invalida'; end if;
  update ar_recruit_citas set marcado = p_marca, marcado_por = v_quien, marcado_at = now(), en_crm = false, updated_at = now()
   where id = p_id and inicio < now() returning * into v;
  if v.id is null then raise exception 'esa cita todavia no ha pasado'; end if;
  return v;
end $f$;
revoke all on function public.ar_cita_marcar(text, text) from public, authenticated;
grant execute on function public.ar_cita_marcar(text, text) to anon;

-- 2) Google sign-in for this dashboard only (the other dashboards keep their own rules).
create table if not exists public.ar_reclut_google (
  email text primary key, nombre text not null, nivel text not null default 'usuario',
  activo boolean not null default true, creado_at timestamptz not null default now());
alter table public.ar_reclut_google enable row level security;
revoke all on public.ar_reclut_google from anon, authenticated;
insert into public.ar_reclut_google (email, nombre, nivel) values
  ('saul@auto-republic.com', 'Saul', 'admin'),
  ('headhunter@auto-republic.com', 'Andreina', 'usuario'),
  ('andreina@auto-republic.com', 'Andreina', 'usuario')
on conflict (email) do nothing;
create or replace function public.ar_sesion_reclut() returns table(nombre text, token text)
language plpgsql security definer set search_path to 'public' as $f$
declare v_email text := lower(btrim(coalesce(auth.jwt()->>'email', ''))); v record;
begin
  select g.nombre, g.nivel into v from ar_reclut_google g where g.email = v_email and g.activo;
  if not found then return; end if;
  nombre := v.nombre; token := ar_sesion_nueva(v_email, v.nombre, v.nivel, 'google');
  return next;
end $f$;
revoke all on function public.ar_sesion_reclut() from public, anon;
grant execute on function public.ar_sesion_reclut() to authenticated;

-- 3) What the candidate said, separate from what the manager decided.
alter table public.ar_interview_scorecards add column if not exists candidato_dijo text;
alter table public.ar_interview_scorecards drop constraint if exists ar_interview_scorecards_dijo_check;
alter table public.ar_interview_scorecards add constraint ar_interview_scorecards_dijo_check
  check (candidato_dijo is null or candidato_dijo in ('si_fecha','si_sin_fecha','lo_piensa','no'));
alter table public.ar_new_hire_lifecycle add column if not exists por_decidir boolean not null default false;

create or replace function public.ar_scorecard_a_ingreso() returns trigger
language plpgsql security definer set search_path to 'public' as $f$
declare v_tel text := right(regexp_replace(coalesce(substring(new.notes from '^☎ ([^\n]*)'), ''), '\D', '', 'g'), 10);
        v_id uuid; v_seg jsonb; v_estado text := 'por_empezar'; v_duda boolean := false; v_txt text;
begin
  if new.decision is null or new.decision = 'no' then return new; end if;
  v_duda := new.decision = 'por_decidir';
  if new.candidato_dijo = 'no' then v_estado := 'no_empezo'; end if;
  if v_tel !~ '^[2-9]\d{9}$' then v_tel := null; end if;
  v_txt := case when v_duda then 'Entrevistado, falta decidir si se aprueba. ' else 'Aprobado en la entrevista. ' end ||
    case when new.candidato_dijo = 'no' then 'Dijo que no va a empezar'
         when new.start_date is not null then 'Dijo que empieza el ' || to_char(new.start_date, 'DD/MM/YYYY')
         when new.candidato_dijo = 'lo_piensa' then 'Dijo que lo está pensando'
         when new.candidato_dijo = 'si_sin_fecha' then 'Dijo que sí empieza, falta el día'
         else 'Falta la fecha de inicio' end;
  v_seg := jsonb_build_array(jsonb_build_object('at', now(), 'by', new.interviewer, 'txt', v_txt));
  if v_tel is not null then
    select id into v_id from ar_new_hire_lifecycle where phone = v_tel and status in ('por_empezar','no_empezo') order by created_at desc limit 1;
  end if;
  if v_id is not null then
    update ar_new_hire_lifecycle set status = v_estado, por_decidir = v_duda, scorecard_id = new.id, location = new.location,
      hire_date = coalesce(new.start_date, hire_date), hiring_manager = new.interviewer,
      seguimiento = seguimiento || v_seg, updated_at = now(), updated_by = new.interviewer where id = v_id;
  else
    insert into ar_new_hire_lifecycle (scorecard_id, candidate_name, location, hire_date, hiring_manager, status, por_decidir, phone, seguimiento, created_by, updated_by)
    values (new.id, new.candidate_name, new.location, new.start_date, new.interviewer, v_estado, v_duda, v_tel, v_seg, new.interviewer, new.interviewer);
  end if;
  return new;
exception when others then
  raise warning 'ar_scorecard_a_ingreso: %', sqlerrm; -- never block the manager's evaluation
  return new;
end $f$;
revoke all on function public.ar_scorecard_a_ingreso() from public, anon, authenticated;
notify pgrst, 'reload schema';
commit;

alter table public.ar_new_hire_lifecycle alter column hire_date drop default; -- it silently put "today" on people without a date
insert into public.ar_reclut_google (email, nombre, nivel) values ('recruitment@auto-republic.com', 'Joma', 'usuario') on conflict (email) do nothing;
