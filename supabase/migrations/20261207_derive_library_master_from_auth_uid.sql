-- Use the authenticated session as the authority for library master checks.
-- The frontend's cached currentUserId is intentionally not trusted for authorization.
create or replace function public._lib_is_room_master(p_user_id uuid, p_room_id uuid)
returns boolean language sql stable security definer
set search_path = public, extensions
as $$
  select auth.uid() is not null and exists (
    select 1 from public.room_members
    where room_id = p_room_id and user_id = auth.uid() and role = 'mestre'
  );
$$;

-- library_store_token and library_update_states now derive the acting user
-- from auth.uid() and no longer reject a valid session because a cached
-- client-side user id differs from the JWT subject.
-- Full function definitions are applied in the matching Supabase migration.
