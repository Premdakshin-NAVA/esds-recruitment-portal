-- ============================================================================
-- UNDO for migration 007 — puts the policies, functions and grants back exactly
-- as they were on 23 Dec 2026 before 007. No data is touched by 007 or by this.
-- WARNING: this reopens the holes 007 closes.
-- ============================================================================

begin;

alter policy "candidates_select" on public.candidates using ((select auth.role()) = 'authenticated');
alter policy "processes_select" on public.processes using ((select auth.role()) = 'authenticated');
alter policy "process_rounds_select" on public.process_rounds using ((select auth.role()) = 'authenticated');
alter policy "timeline_select" on public.timeline_events using ((select auth.role()) = 'authenticated');
alter policy "round_int_select" on public.round_interviewers using ((select auth.role()) = 'authenticated');
alter policy "comments_select" on public.comments using ((select auth.role()) = 'authenticated');
alter policy "team_select" on public.team_members using ((select auth.role()) = 'authenticated');
alter policy "tef_ratings_select" on public.tef_ratings using ((select auth.role()) = 'authenticated');
alter policy "tef_hr_select" on public.tef_hr using ((select auth.role()) = 'authenticated');
alter policy "profiles_select" on public.profiles using ((select auth.role()) = 'authenticated');
alter policy "comp select" on public.candidate_comp using (
  (select public.app_role()) in ('admin','ta','developer')
  or exists (select 1 from public.processes p
             where p.candidate_id = candidate_comp.candidate_id and p.sal_visible));
alter policy "comments_insert" on public.comments with check ((select auth.role()) = 'authenticated');
alter policy "feedback insert" on public.feedback with check ((select auth.role()) = 'authenticated');
alter policy "notif insert"    on public.notifications with check ((select auth.role()) = 'authenticated');
alter policy "timeline_delete" on public.timeline_events using ((select public.app_role()) in ('admin','ta','developer'));
alter policy "tef_ratings_insert" on public.tef_ratings with check (
  (select public.app_role()) in ('admin','developer') or hm_name = (select public.app_name()));
alter policy "tef_ratings_update" on public.tef_ratings using (
  (select public.app_role()) in ('admin','developer') or hm_name = (select public.app_name())) with check (
  (select public.app_role()) in ('admin','developer') or hm_name = (select public.app_name()));

drop trigger if exists trg_stamp_author on public.comments;
drop trigger if exists trg_stamp_author on public.feedback;
drop trigger if exists trg_stamp_author on public.timeline_events;
drop function if exists public.stamp_author();

create or replace function public.app_role()
returns text language sql stable security definer set search_path = ''
as $$ select role from public.profiles where id = auth.uid() $$;

create or replace function public.app_name()
returns text language sql stable security definer set search_path = ''
as $$ select full_name from public.profiles where id = auth.uid() $$;

create or replace function public.enforce_profile_defaults()
returns trigger language plpgsql security definer set search_path = '' as $$
declare jwt_email text; prov_role text;
begin
  if (select auth.role()) = 'authenticated'
     and coalesce((select public.app_role()),'') not in ('admin','developer') then
    jwt_email := (select auth.jwt()->>'email');
    if jwt_email is not null then new.email := jwt_email; end if;
    select role into prov_role from public.role_provisioning where lower(email)=lower(coalesce(jwt_email,new.email));
    new.role := coalesce(prov_role,'hm');
  end if;
  return new;
end $$;

create or replace function public.prevent_role_change()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if (select auth.role()) = 'authenticated'
     and coalesce((select public.app_role()),'') not in ('admin','developer') then
    if new.role is distinct from old.role then
      raise exception 'Only admins can change roles';
    end if;
    if new.full_name is distinct from old.full_name then
      raise exception 'Only admins can change display names';
    end if;
  end if;
  return new;
end $$;

revoke update (read) on public.notifications from authenticated;
grant all on all tables in schema public to anon, authenticated;
alter default privileges in schema public grant all on tables to anon;
grant execute on function public.app_role(), public.app_name(),
  public.enforce_profile_defaults(), public.prevent_role_change() to public, anon, authenticated;

commit;
