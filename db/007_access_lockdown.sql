-- ============================================================================
-- Migration 007 — ACCESS LOCKDOWN
-- Undo: 007_access_lockdown_rollback.sql
--
-- Before this, reads only required "signed in". Anyone with a login but no
-- profile, and anyone deactivated, could still read every candidate; and any
-- new sign-up was given an HM profile automatically.
--
-- After this:
--   * Only people with an ACTIVE profile can read or write anything.
--   * A profile can only be created for an email an admin has invited.
--   * Signed-out callers (anon key) have no table access at all.
--   * Names on comments, timeline entries and feedback come from the login.
--   * HMs can rate only the candidates they are assigned to interview.
-- ============================================================================

begin;

-- 1) Role helpers: a deactivated person has no role ---------------------------
create or replace function public.app_role()
returns text language sql stable security definer set search_path = ''
as $$ select role from public.profiles where id = (select auth.uid()) and coalesce(is_active, true) $$;

create or replace function public.app_name()
returns text language sql stable security definer set search_path = ''
as $$ select full_name from public.profiles where id = (select auth.uid()) and coalesce(is_active, true) $$;

-- 2) Reads need an active profile, not just a login ---------------------------
alter policy "candidates_select" on public.candidates using ((select public.app_role()) is not null);
alter policy "processes_select" on public.processes using ((select public.app_role()) is not null);
alter policy "process_rounds_select" on public.process_rounds using ((select public.app_role()) is not null);
alter policy "timeline_select" on public.timeline_events using ((select public.app_role()) is not null);
alter policy "round_int_select" on public.round_interviewers using ((select public.app_role()) is not null);
alter policy "comments_select" on public.comments using ((select public.app_role()) is not null);
alter policy "team_select" on public.team_members using ((select public.app_role()) is not null);
alter policy "tef_ratings_select" on public.tef_ratings using ((select public.app_role()) is not null);
alter policy "tef_hr_select" on public.tef_hr using ((select public.app_role()) is not null);
alter policy "profiles_select" on public.profiles
  using (id = (select auth.uid()) or (select public.app_role()) is not null);
alter policy "comp select" on public.candidate_comp using (
  (select public.app_role()) in ('admin','ta','developer')
  or ((select public.app_role()) is not null
      and exists (select 1 from public.processes p
                  where p.candidate_id = candidate_comp.candidate_id and p.sal_visible)));

-- 3) Writes -------------------------------------------------------------------
alter policy "comments_insert" on public.comments with check ((select public.app_role()) is not null);
alter policy "feedback insert" on public.feedback with check ((select public.app_role()) is not null);
alter policy "notif insert"    on public.notifications with check ((select public.app_role()) is not null);

-- The timeline is the audit trail: only admins may delete from it.
alter policy "timeline_delete" on public.timeline_events using ((select public.app_role()) in ('admin','developer'));

-- HMs rate only where they are the assigned interviewer. (tef_ratings.round_id
-- holds the process id, see saveTEF() in index.html.)
alter policy "tef_ratings_insert" on public.tef_ratings with check (
  (select public.app_role()) in ('admin','developer')
  or (hm_name = (select public.app_name())
      and exists (select 1 from public.process_rounds pr
                  where pr.process_id = tef_ratings.round_id
                    and pr.hm_name = (select public.app_name()))));
alter policy "tef_ratings_update" on public.tef_ratings using (
  (select public.app_role()) in ('admin','developer')
  or (hm_name = (select public.app_name())
      and exists (select 1 from public.process_rounds pr
                  where pr.process_id = tef_ratings.round_id
                    and pr.hm_name = (select public.app_name()))))
  with check (
  (select public.app_role()) in ('admin','developer')
  or (hm_name = (select public.app_name())
      and exists (select 1 from public.process_rounds pr
                  where pr.process_id = tef_ratings.round_id
                    and pr.hm_name = (select public.app_name()))));

-- 4) New profiles: invited emails only ----------------------------------------
create or replace function public.enforce_profile_defaults()
returns trigger language plpgsql security definer set search_path = '' as $$
declare jwt_email text; inv public.role_provisioning%rowtype;
begin
  if (select auth.role()) = 'authenticated'
     and coalesce((select public.app_role()),'') not in ('admin','developer') then
    jwt_email := lower(coalesce((select auth.jwt()->>'email'),''));
    select * into inv from public.role_provisioning where lower(email) = jwt_email;
    if not found then
      raise exception 'This account has not been invited to the portal';
    end if;
    new.email     := jwt_email;
    new.role      := inv.role;
    new.is_active := true;
    -- Ratings and notifications are matched by display name, so the name comes
    -- from the invite and can never copy an existing person's.
    new.full_name := coalesce(nullif(trim(inv.full_name),''), jwt_email);
    if exists (select 1 from public.profiles where lower(full_name) = lower(new.full_name)) then
      new.full_name := new.full_name || ' (' || jwt_email || ')';
    end if;
  end if;
  return new;
end $$;

-- 5) Own profile: nothing that grants access can be self-edited ----------------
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
    if new.is_active is distinct from old.is_active
       or new.email is distinct from old.email
       or new.id is distinct from old.id then
      raise exception 'Only admins can change account details';
    end if;
  end if;
  return new;
end $$;

-- 6) Authorship comes from the login, not from the browser ---------------------
create or replace function public.stamp_author()
returns trigger language plpgsql security definer set search_path = '' as $$
declare who text;
begin
  if (select auth.role()) is distinct from 'authenticated' then return new; end if;
  who := (select public.app_name()) || ' (' || upper((select public.app_role())) || ')';
  if tg_table_name = 'timeline_events' then
    if tg_op = 'UPDATE' then
      new.updated_by := old.updated_by;
      new.updated_by_name := old.updated_by_name;
      new.created_at := old.created_at;
    else
      new.updated_by := (select auth.uid())::text;
      new.updated_by_name := who;
      new.created_at := now();
    end if;
  elsif tg_table_name = 'comments' then
    new.by_id := (select auth.uid())::text;
    new.by_name := who;
    new.created_at := now();
  else
    new.by_id := (select auth.uid());
    new.by_name := who;
    new.created_at := now();
  end if;
  return new;
end $$;

drop trigger if exists trg_stamp_author on public.comments;
create trigger trg_stamp_author before insert on public.comments
  for each row execute function public.stamp_author();
drop trigger if exists trg_stamp_author on public.feedback;
create trigger trg_stamp_author before insert on public.feedback
  for each row execute function public.stamp_author();
drop trigger if exists trg_stamp_author on public.timeline_events;
create trigger trg_stamp_author before insert or update on public.timeline_events
  for each row execute function public.stamp_author();

-- 7) Grants --------------------------------------------------------------------
-- The portal has no signed-out features, so the public key gets nothing.
revoke all on all tables in schema public from anon;
alter default privileges in schema public revoke all on tables from anon;
-- TRUNCATE ignores row-level security.
revoke truncate, trigger, references on all tables in schema public from authenticated;
-- A notification can be marked read, not rewritten or re-addressed.
revoke update on public.notifications from authenticated;
grant update (read) on public.notifications to authenticated;
-- Policies need the two helpers; nobody needs to call the trigger functions.
revoke execute on function public.app_role(), public.app_name() from public, anon;
grant execute on function public.app_role(), public.app_name() to authenticated;
revoke execute on function public.enforce_profile_defaults(), public.prevent_role_change(),
  public.stamp_author() from public, anon, authenticated;

commit;
