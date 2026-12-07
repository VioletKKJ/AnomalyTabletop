-- Restore the original PostgREST callable role for the library/state RPCs.
-- These SECURITY DEFINER functions still validate auth.uid() and room-master/member
-- permissions internally; this grant only prevents the gateway-level 42501 error.
grant execute on function public.library_spawn(uuid,uuid,uuid,double precision,double precision) to anon;
grant execute on function public.library_update_states(uuid,uuid,text[],integer,integer[]) to anon;
grant execute on function public.get_scene_token_states(uuid,uuid) to anon;
grant execute on function public.get_player_token_states(uuid,uuid) to anon;
grant execute on function public.set_active_state(uuid,uuid,integer) to anon;
grant execute on function public.add_token_state(uuid,uuid,text) to anon;
grant execute on function public.copy_token_state_assets(uuid,uuid,uuid) to anon;
grant execute on function public.restore_token_state_assets(uuid,uuid,jsonb) to anon;
