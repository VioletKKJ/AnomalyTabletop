-- Restore Anomaly VTT's legacy room_members identity model.
-- This project passes currentUserId from the client; auth.uid() is not populated
-- by its existing room identity flow. Existing table RLS settings are untouched.
create or replace function public._lib_is_room_master(p_user_id uuid,p_room_id uuid)
returns boolean language sql stable security definer
set search_path=public,extensions
as $$
 select p_user_id is not null and exists(
   select 1 from public.room_members
   where room_id=p_room_id and user_id=p_user_id and role='mestre'
 );
$$;

create or replace function public.library_list(p_user_id uuid,p_room_id uuid)
returns jsonb language plpgsql stable security definer
set search_path=public,extensions
as $$
begin
 if not public._lib_is_room_master(p_user_id,p_room_id) then raise exception 'Só o mestre acessa a biblioteca'; end if;
 return jsonb_build_object(
  'folders',coalesce((select jsonb_agg(to_jsonb(f) order by f.name) from public.token_library_folders f where f.room_id=p_room_id),'[]'::jsonb),
  'items',coalesce((select jsonb_agg(to_jsonb(i) order by i.name) from public.token_library_items i where i.room_id=p_room_id),'[]'::jsonb)
 );
end;
$$;

create or replace function public.library_spawn(p_user_id uuid,p_item_id uuid,p_scene_id uuid,p_x double precision,p_y double precision)
returns jsonb language plpgsql security definer
set search_path=public,extensions
as $$
declare i public.token_library_items%rowtype; v_room uuid; v_z double precision; t public.tokens%rowtype;
begin
 select room_id into v_room from public.scenes where id=p_scene_id;
 if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then raise exception 'Só o mestre acessa a biblioteca'; end if;
 select * into i from public.token_library_items where id=p_item_id;
 if not found then raise exception 'Item não encontrado'; end if;
 if v_room is distinct from i.room_id then raise exception 'Essa cena é de outra mesa'; end if;
 select coalesce(max(z),0)+1 into v_z from public.tokens where scene_id=p_scene_id;
 insert into public.tokens(scene_id,src_url,x,y,size,z,rotation,flip_x,states,active_state,active_state_url,player_allowed_states,name,tint,tint_amount,opacity,vision_enabled,vision_radius,library_item_id,name_hidden)
 values(p_scene_id,i.src_url,p_x,p_y,i.size,v_z,i.rotation,i.flip_x,array[]::text[],i.active_state,
 case when coalesce(i.active_state,0)>0 then i.states[i.active_state] else null end,
 coalesce(i.player_allowed_states,array[]::integer[]),i.name,i.tint,i.tint_amount,i.opacity,i.vision_enabled,i.vision_radius,i.id,i.name_hidden)
 returning * into t;
 insert into public.token_state_assets(token_id,state_index,asset_url)
 select t.id,u.ordinality::integer,u.asset_url from unnest(coalesce(i.states,array[]::text[])) with ordinality as u(asset_url,ordinality)
 where nullif(u.asset_url,'') is not null;
 return to_jsonb(t);
end;
$$;

create or replace function public.library_store_token(p_user_id uuid,p_token_id uuid,p_folder_id uuid)
returns jsonb language plpgsql security definer
set search_path=public,extensions
as $$
declare t public.tokens%rowtype; v_room uuid; v_item public.token_library_items%rowtype; v_states text[];
begin
 select * into t from public.tokens where id=p_token_id;
 if not found then raise exception 'Token não encontrado'; end if;
 select room_id into v_room from public.scenes where id=t.scene_id;
 if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then raise exception 'Só o mestre acessa a biblioteca'; end if;
 if p_folder_id is not null and not exists(select 1 from public.token_library_folders where id=p_folder_id and room_id=v_room) then raise exception 'Pasta inválida'; end if;
 select coalesce(array_agg(a.asset_url order by a.state_index),array[]::text[]) into v_states from public.token_state_assets a where a.token_id=p_token_id;
 update public.token_library_items set name=coalesce(nullif(t.name,''),name),src_url=t.src_url,size=t.size,rotation=t.rotation,flip_x=t.flip_x,states=v_states,active_state=t.active_state,player_allowed_states=coalesce(t.player_allowed_states,array[]::integer[]),tint=t.tint,tint_amount=t.tint_amount,opacity=t.opacity,vision_enabled=t.vision_enabled,vision_radius=t.vision_radius,name_hidden=t.name_hidden
 where id=t.library_item_id and room_id=v_room returning * into v_item;
 if not found then
  insert into public.token_library_items(room_id,folder_id,name,src_url,size,rotation,flip_x,states,active_state,player_allowed_states,tint,tint_amount,opacity,vision_enabled,vision_radius,name_hidden)
  values(v_room,p_folder_id,coalesce(nullif(t.name,''),'Token'),t.src_url,t.size,t.rotation,t.flip_x,v_states,t.active_state,coalesce(t.player_allowed_states,array[]::integer[]),t.tint,t.tint_amount,t.opacity,t.vision_enabled,t.vision_radius,t.name_hidden) returning * into v_item;
 end if;
 delete from public.tokens where id=p_token_id;
 return to_jsonb(v_item);
end;
$$;

create or replace function public.library_update_states(p_user_id uuid,p_item_id uuid,p_states text[],p_active_state integer default 0,p_player_allowed_states integer[] default '{}')
returns jsonb language plpgsql security definer
set search_path=public,extensions
as $$
declare v_room uuid; v_states text[]:=coalesce(p_states,array[]::text[]); v_allowed integer[]; v_active integer; v_item public.token_library_items%rowtype;
begin
 select room_id into v_room from public.token_library_items where id=p_item_id;
 if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then raise exception 'Sem permissão para editar este token'; end if;
 if coalesce(array_length(v_states,1),0)>30 or exists(select 1 from unnest(v_states) u where u is null or u='' or length(u)>4096) then raise exception 'Estados inválidos'; end if;
 v_active:=greatest(0,least(coalesce(p_active_state,0),coalesce(array_length(v_states,1),0)));
 select coalesce(array_agg(distinct n order by n),array[]::integer[]) into v_allowed from unnest(coalesce(p_player_allowed_states,array[]::integer[])) n where n between 0 and coalesce(array_length(v_states,1),0);
 update public.token_library_items set states=v_states,active_state=v_active,player_allowed_states=v_allowed where id=p_item_id returning * into v_item;
 delete from public.token_state_assets a using public.tokens t where a.token_id=t.id and t.library_item_id=p_item_id;
 insert into public.token_state_assets(token_id,state_index,asset_url)
 select t.id,u.ordinality::integer,u.asset_url from public.tokens t cross join lateral unnest(v_states) with ordinality as u(asset_url,ordinality)
 where t.library_item_id=p_item_id and nullif(u.asset_url,'') is not null;
 update public.tokens set states=array[]::text[],active_state=v_active,active_state_url=case when v_active>0 then v_states[v_active] else null end,player_allowed_states=v_allowed where library_item_id=p_item_id;
 return to_jsonb(v_item);
end;
$$;

create or replace function public.set_active_state(p_user_id uuid,p_token_id uuid,p_state integer)
returns void language plpgsql security definer
set search_path=public,extensions
as $$
declare v_room uuid; v_count integer; v_allowed integer[];
begin
 select s.room_id,coalesce(array_length(t.states,1),0),coalesce(t.player_allowed_states,array[]::integer[]) into v_room,v_count,v_allowed
 from public.tokens t join public.scenes s on s.id=t.scene_id where t.id=p_token_id;
 if v_room is null then raise exception 'Token não encontrado'; end if;
 if not public._lib_is_room_master(p_user_id,v_room) and not (p_state=any(v_allowed)) then raise exception 'Estado não permitido para jogadores'; end if;
 if p_state<0 or p_state>v_count then raise exception 'Estado inválido'; end if;
 update public.tokens set active_state=p_state,active_state_url=case when p_state=0 then null else (select asset_url from public.token_state_assets where token_id=p_token_id and state_index=p_state) end where id=p_token_id;
end;
$$;

-- Match the tabletop's existing RPC-mediated access model for the new table.
alter table public.token_state_assets disable row level security;
