-- Derive library authorization from the authenticated session, not the
-- potentially stale client-side currentUserId value. Existing RLS settings
-- on the library/tokens tables are intentionally left unchanged.

create or replace function public._lib_is_room_master(p_user_id uuid, p_room_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, extensions
as $$
  select auth.uid() is not null and exists (
    select 1 from public.room_members
    where room_id = p_room_id
      and user_id = auth.uid()
      and role = 'mestre'
  );
$$;

create or replace function public.library_store_token(p_user_id uuid, p_token_id uuid, p_folder_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  t public.tokens%rowtype;
  v_room uuid;
  v_item public.token_library_items%rowtype;
  v_states text[];
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null then raise exception 'Sessão inválida'; end if;
  select * into t from public.tokens where id=p_token_id;
  if not found then raise exception 'Token não encontrado'; end if;
  select room_id into v_room from public.scenes where id=t.scene_id;
  if v_room is null or not public._lib_is_room_master(v_user_id,v_room) then
    raise exception 'Só o mestre acessa a biblioteca';
  end if;
  if p_folder_id is not null and not exists (
    select 1 from public.token_library_folders where id=p_folder_id and room_id=v_room
  ) then raise exception 'Pasta inválida'; end if;

  select coalesce(array_agg(a.asset_url order by a.state_index),array[]::text[])
  into v_states from public.token_state_assets a where a.token_id=p_token_id;

  update public.token_library_items set
    name=coalesce(nullif(t.name,''),name),src_url=t.src_url,size=t.size,rotation=t.rotation,
    flip_x=t.flip_x,states=v_states,active_state=t.active_state,
    player_allowed_states=coalesce(t.player_allowed_states,array[]::integer[]),
    tint=t.tint,tint_amount=t.tint_amount,opacity=t.opacity,
    vision_enabled=t.vision_enabled,vision_radius=t.vision_radius,name_hidden=t.name_hidden
  where id=t.library_item_id and room_id=v_room
  returning * into v_item;

  if not found then
    insert into public.token_library_items(
      room_id,folder_id,name,src_url,size,rotation,flip_x,states,active_state,
      player_allowed_states,tint,tint_amount,opacity,vision_enabled,vision_radius,name_hidden
    ) values (
      v_room,p_folder_id,coalesce(nullif(t.name,''),'Token'),t.src_url,t.size,t.rotation,
      t.flip_x,v_states,t.active_state,coalesce(t.player_allowed_states,array[]::integer[]),
      t.tint,t.tint_amount,t.opacity,t.vision_enabled,t.vision_radius,t.name_hidden
    ) returning * into v_item;
  end if;

  delete from public.tokens where id=p_token_id;
  return to_jsonb(v_item);
end;
$$;

create or replace function public.library_update_states(
  p_user_id uuid, p_item_id uuid, p_states text[],
  p_active_state integer default 0, p_player_allowed_states integer[] default '{}'
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_room uuid;
  v_states text[];
  v_allowed integer[];
  v_active integer;
  v_item public.token_library_items%rowtype;
  v_user_id uuid := auth.uid();
begin
  select room_id into v_room from public.token_library_items where id = p_item_id;
  if v_user_id is null or v_room is null
     or not public._lib_is_room_master(v_user_id, v_room) then
    raise exception 'Sem permissão para editar este token';
  end if;

  v_states := coalesce(p_states, array[]::text[]);
  if coalesce(array_length(v_states, 1), 0) > 30 then
    raise exception 'Um token pode ter no máximo 30 estados';
  end if;
  if exists (select 1 from unnest(v_states) u where u is null or length(u) > 4096 or u = '') then
    raise exception 'Estado inválido';
  end if;

  v_active := greatest(0, least(coalesce(p_active_state, 0), coalesce(array_length(v_states, 1), 0)));
  select coalesce(array_agg(distinct n order by n), array[]::integer[])
  into v_allowed
  from unnest(coalesce(p_player_allowed_states,array[]::integer[])) n
  where n between 0 and coalesce(array_length(v_states,1),0);

  update public.token_library_items
  set states = v_states, active_state = v_active, player_allowed_states = v_allowed
  where id = p_item_id returning * into v_item;

  update public.tokens
  set states = array[]::text[],
      active_state = v_active,
      active_state_url = case when v_active > 0 then v_states[v_active] else null end,
      player_allowed_states = v_allowed
  where library_item_id = p_item_id;

  delete from public.token_state_assets a
  using public.tokens t
  where a.token_id = t.id and t.library_item_id = p_item_id;

  insert into public.token_state_assets(token_id,state_index,asset_url)
  select t.id, u.ordinality::integer, u.asset_url
  from public.tokens t
  cross join lateral unnest(v_states) with ordinality as u(asset_url,ordinality)
  where t.library_item_id = p_item_id and nullif(u.asset_url,'') is not null;

  return to_jsonb(v_item);
end;
$$;
