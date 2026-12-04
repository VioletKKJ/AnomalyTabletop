-- Anomaly VTT: library token state editing and board-to-library synchronization
-- Applied to the linked Supabase project on 2026-12-04.

create or replace function public.library_update_states(
  p_user_id uuid,
  p_item_id uuid,
  p_states text[],
  p_active_state integer default 0
) returns jsonb
language plpgsql
security definer
set search_path to 'public','extensions'
as $$
declare
  v_room uuid;
  v_states text[];
  v_active integer;
  v_item public.token_library_items%rowtype;
begin
  select room_id into v_room from public.token_library_items where id = p_item_id;
  if v_room is null or p_user_id is distinct from auth.uid()
     or not public._lib_is_room_master(p_user_id, v_room) then
    raise exception 'Sem permissão para editar este token';
  end if;
  v_states := coalesce(p_states, array[]::text[]);
  if coalesce(array_length(v_states, 1), 0) > 30 then
    raise exception 'Um token pode ter no máximo 30 estados';
  end if;
  if exists (select 1 from unnest(v_states) u where u is null or length(u) > 4096) then
    raise exception 'Estado inválido';
  end if;
  v_active := greatest(0, least(coalesce(p_active_state, 0), coalesce(array_length(v_states, 1), 0)));
  update public.token_library_items set states = v_states, active_state = v_active
  where id = p_item_id returning * into v_item;
  update public.tokens set states = v_states, active_state = v_active where library_item_id = p_item_id;
  return to_jsonb(v_item);
end;
$$;

create or replace function public.sync_token_to_library_item()
returns trigger
language plpgsql
security definer
set search_path to 'public','extensions'
as $$
begin
  if new.library_item_id is not null then
    update public.token_library_items
    set name = coalesce(nullif(new.name, ''), name),
        src_url = new.src_url, size = new.size, rotation = new.rotation,
        flip_x = new.flip_x, states = new.states, active_state = new.active_state,
        tint = new.tint, tint_amount = new.tint_amount, opacity = new.opacity,
        vision_enabled = new.vision_enabled, vision_radius = new.vision_radius,
        name_hidden = new.name_hidden
    where id = new.library_item_id;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_sync_token_to_library_item on public.tokens;
create trigger trg_sync_token_to_library_item
after update of name, src_url, size, rotation, flip_x, states, active_state,
  tint, tint_amount, opacity, vision_enabled, vision_radius, name_hidden
on public.tokens for each row
when (new.library_item_id is not null)
execute function public.sync_token_to_library_item();

-- Until per-state player permissions are implemented, only the room master
-- may change a token's active state. This closes the previous unrestricted RPC.
create or replace function public.set_active_state(p_user_id uuid, p_token_id uuid, p_state integer)
returns void
language plpgsql
security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid; v_count integer;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select s.room_id, coalesce(array_length(t.states, 1), 0)
    into v_room, v_count
  from public.tokens t join public.scenes s on s.id = t.scene_id
  where t.id = p_token_id;
  if v_room is null or not public._lib_is_room_master(p_user_id, v_room) then
    raise exception 'Somente o mestre pode alterar estados';
  end if;
  if p_state < 0 or p_state > v_count then raise exception 'Estado inválido'; end if;
  update public.tokens set active_state = p_state where id = p_token_id;
end;
$$;

revoke all on function public.library_update_states(uuid,uuid,text[],integer) from public;
grant execute on function public.library_update_states(uuid,uuid,text[],integer) to authenticated;
revoke all on function public.set_active_state(uuid,uuid,integer) from public;
grant execute on function public.set_active_state(uuid,uuid,integer) to authenticated;
