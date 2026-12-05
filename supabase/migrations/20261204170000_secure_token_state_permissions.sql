-- Secure token states: private assets, master-only access, and player allow-lists.
-- Applied to the linked Supabase project on 2026-12-04.

begin;

alter table public.tokens
  add column if not exists active_state_url text,
  add column if not exists player_allowed_states integer[] not null default '{}';
alter table public.token_library_items
  add column if not exists player_allowed_states integer[] not null default '{}';

create table if not exists public.token_state_assets (
  token_id uuid not null references public.tokens(id) on delete cascade,
  state_index integer not null check (state_index > 0),
  asset_url text not null check (length(asset_url) <= 4096),
  created_at timestamptz not null default now(),
  primary key (token_id,state_index)
);
alter table public.token_state_assets enable row level security;
revoke all on public.token_state_assets from anon,authenticated;
grant select on public.token_state_assets to authenticated;
drop policy if exists "Masters can read token state assets" on public.token_state_assets;
create policy "Masters can read token state assets"
on public.token_state_assets for select to authenticated
using (
  exists (
    select 1 from public.tokens t
    join public.scenes s on s.id=t.scene_id
    join public.room_members rm on rm.room_id=s.room_id
    where t.id=token_state_assets.token_id
      and rm.user_id=(select auth.uid()) and rm.role='mestre'
  )
);

insert into public.token_state_assets(token_id,state_index,asset_url)
select t.id,u.ordinality::integer,u.asset_url
from public.tokens t
cross join lateral unnest(coalesce(t.states,array[]::text[])) with ordinality u(asset_url,ordinality)
where nullif(u.asset_url,'') is not null
on conflict(token_id,state_index) do update set asset_url=excluded.asset_url;

update public.tokens t
set active_state_url=case when coalesce(t.active_state,0)>0 then (
      select a.asset_url from public.token_state_assets a
      where a.token_id=t.id and a.state_index=t.active_state
    ) else null end,
    states=array[]::text[];

update public.tokens t
set player_allowed_states=coalesce(i.player_allowed_states,array[]::integer[])
from public.token_library_items i where t.library_item_id=i.id;

create or replace function public.sync_token_to_library_item()
returns trigger language plpgsql security definer
set search_path to 'public','extensions'
as $$
begin
  if new.library_item_id is not null then
    update public.token_library_items
    set name=coalesce(nullif(new.name,''),name),src_url=new.src_url,size=new.size,
        rotation=new.rotation,flip_x=new.flip_x,active_state=new.active_state,
        player_allowed_states=new.player_allowed_states,tint=new.tint,
        tint_amount=new.tint_amount,opacity=new.opacity,vision_enabled=new.vision_enabled,
        vision_radius=new.vision_radius,name_hidden=new.name_hidden
    where id=new.library_item_id;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_sync_token_to_library_item on public.tokens;
create trigger trg_sync_token_to_library_item
after update of name,src_url,size,rotation,flip_x,active_state,player_allowed_states,
  tint,tint_amount,opacity,vision_enabled,vision_radius,name_hidden
on public.tokens for each row when (new.library_item_id is not null)
execute function public.sync_token_to_library_item();

create or replace function public.library_spawn(
  p_user_id uuid,p_item_id uuid,p_scene_id uuid,p_x double precision,p_y double precision
) returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare i public.token_library_items%rowtype; v_room uuid; v_z double precision; t public.tokens%rowtype;
begin
  select * into i from public.token_library_items where id=p_item_id;
  if not found then raise exception 'Item não encontrado'; end if;
  select room_id into v_room from public.scenes where id=p_scene_id;
  if v_room is distinct from i.room_id then raise exception 'Essa cena é de outra mesa'; end if;
  if p_user_id is distinct from auth.uid() or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Só o mestre acessa a biblioteca';
  end if;
  select coalesce(max(z),0)+1 into v_z from public.tokens where scene_id=p_scene_id;
  insert into public.tokens(scene_id,src_url,x,y,size,z,rotation,flip_x,states,active_state,
    active_state_url,player_allowed_states,name,tint,tint_amount,opacity,vision_enabled,
    vision_radius,library_item_id,name_hidden)
  values(p_scene_id,i.src_url,p_x,p_y,i.size,v_z,i.rotation,i.flip_x,array[]::text[],i.active_state,
    case when coalesce(i.active_state,0)>0 then i.states[i.active_state] else null end,
    coalesce(i.player_allowed_states,array[]::integer[]),i.name,i.tint,i.tint_amount,i.opacity,
    i.vision_enabled,i.vision_radius,i.id,i.name_hidden)
  returning * into t;
  insert into public.token_state_assets(token_id,state_index,asset_url)
  select t.id,u.ordinality::integer,u.asset_url
  from unnest(coalesce(i.states,array[]::text[])) with ordinality u(asset_url,ordinality)
  where nullif(u.asset_url,'') is not null;
  return to_jsonb(t);
end;
$$;

drop function if exists public.library_update_states(uuid,uuid,text[],integer);
create or replace function public.library_update_states(
  p_user_id uuid,p_item_id uuid,p_states text[],p_active_state integer default 0,
  p_player_allowed_states integer[] default '{}'
) returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid; v_states text[]; v_allowed integer[]; v_active integer; v_item public.token_library_items%rowtype;
begin
  select room_id into v_room from public.token_library_items where id=p_item_id;
  if v_room is null or p_user_id is distinct from auth.uid()
     or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Sem permissão para editar este token';
  end if;
  v_states:=coalesce(p_states,array[]::text[]);
  if coalesce(array_length(v_states,1),0)>30 then raise exception 'Um token pode ter no máximo 30 estados'; end if;
  if exists(select 1 from unnest(v_states) u where u is null or u='' or length(u)>4096) then
    raise exception 'Estado inválido';
  end if;
  v_active:=greatest(0,least(coalesce(p_active_state,0),coalesce(array_length(v_states,1),0)));
  select coalesce(array_agg(distinct n order by n),array[]::integer[]) into v_allowed
  from unnest(coalesce(p_player_allowed_states,array[]::integer[])) n
  where n between 0 and coalesce(array_length(v_states,1),0);
  update public.token_library_items set states=v_states,active_state=v_active,player_allowed_states=v_allowed
  where id=p_item_id returning * into v_item;
  update public.tokens set states=array[]::text[],active_state=v_active,
    active_state_url=case when v_active>0 then v_states[v_active] else null end,
    player_allowed_states=v_allowed
  where library_item_id=p_item_id;
  delete from public.token_state_assets a using public.tokens t
  where a.token_id=t.id and t.library_item_id=p_item_id;
  insert into public.token_state_assets(token_id,state_index,asset_url)
  select t.id,u.ordinality::integer,u.asset_url
  from public.tokens t cross join lateral unnest(v_states) with ordinality u(asset_url,ordinality)
  where t.library_item_id=p_item_id and nullif(u.asset_url,'') is not null;
  return to_jsonb(v_item);
end;
$$;

create or replace function public.get_scene_token_states(p_user_id uuid,p_scene_id uuid)
returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select room_id into v_room from public.scenes where id=p_scene_id;
  if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Somente o mestre pode consultar todos os estados';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('token_id',a.token_id,'state_index',a.state_index,'asset_url',a.asset_url)
    order by a.token_id,a.state_index) from public.token_state_assets a
    join public.tokens t on t.id=a.token_id where t.scene_id=p_scene_id),'[]'::jsonb);
end;
$$;

create or replace function public.get_player_token_states(p_user_id uuid,p_scene_id uuid)
returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select room_id into v_room from public.scenes where id=p_scene_id;
  if v_room is null or not exists(select 1 from public.room_members rm
    where rm.room_id=v_room and rm.user_id=p_user_id and rm.role<>'mestre') then
    raise exception 'Sem permissão para consultar estados';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('token_id',t.id,'state_index',a.state_index,'asset_url',a.asset_url)
    order by t.id,a.state_index) from public.tokens t
    join public.token_state_assets a on a.token_id=t.id
    where t.scene_id=p_scene_id and a.state_index=any(coalesce(t.player_allowed_states,array[]::integer[]))
  ),'[]'::jsonb);
end;
$$;

create or replace function public.set_active_state(p_user_id uuid,p_token_id uuid,p_state integer)
returns void language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid; v_count integer; v_role text; v_url text; v_allowed integer[];
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  if p_state is null then raise exception 'Estado inválido'; end if;
  select s.room_id,coalesce((select max(a.state_index) from public.token_state_assets a where a.token_id=t.id),0),
    rm.role,t.player_allowed_states into v_room,v_count,v_role,v_allowed
  from public.tokens t join public.scenes s on s.id=t.scene_id
  join public.room_members rm on rm.room_id=s.room_id and rm.user_id=p_user_id
  where t.id=p_token_id;
  if v_room is null then raise exception 'Token não encontrado ou sem acesso'; end if;
  if v_role<>'mestre' and not(p_state=any(coalesce(v_allowed,array[]::integer[]))) then
    raise exception 'O mestre não liberou esse estado';
  end if;
  if p_state<0 or p_state>v_count then raise exception 'Estado inválido'; end if;
  if p_state>0 and not exists(select 1 from public.token_state_assets a where a.token_id=p_token_id and a.state_index=p_state) then
    raise exception 'Estado inválido';
  end if;
  select asset_url into v_url from public.token_state_assets where token_id=p_token_id and state_index=p_state;
  update public.tokens set active_state=p_state,active_state_url=v_url where id=p_token_id;
end;
$$;

create or replace function public.add_token_state(p_user_id uuid,p_token_id uuid,p_url text)
returns void language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid; v_index integer;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select s.room_id into v_room from public.tokens t join public.scenes s on s.id=t.scene_id where t.id=p_token_id;
  if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then raise exception 'Só o mestre pode adicionar estados'; end if;
  if p_url is null or length(p_url)>4096 then raise exception 'Estado inválido'; end if;
  select coalesce(max(state_index),0)+1 into v_index from public.token_state_assets where token_id=p_token_id;
  insert into public.token_state_assets(token_id,state_index,asset_url) values(p_token_id,v_index,p_url);
  update public.tokens set active_state=v_index,active_state_url=p_url where id=p_token_id;
end;
$$;

create or replace function public.library_store_token(p_user_id uuid,p_token_id uuid,p_folder_id uuid)
returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare t public.tokens%rowtype; v_room uuid; v_item public.token_library_items%rowtype; v_states text[];
begin
  select * into t from public.tokens where id=p_token_id;
  if not found then raise exception 'Token não encontrado'; end if;
  select room_id into v_room from public.scenes where id=t.scene_id;
  if v_room is null or p_user_id is distinct from auth.uid() or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Só o mestre acessa a biblioteca';
  end if;
  if p_folder_id is not null and not exists(select 1 from public.token_library_folders where id=p_folder_id and room_id=v_room) then
    raise exception 'Pasta inválida';
  end if;
  select coalesce(array_agg(a.asset_url order by a.state_index),array[]::text[]) into v_states
  from public.token_state_assets a where a.token_id=p_token_id;
  update public.token_library_items set name=coalesce(nullif(t.name,''),name),src_url=t.src_url,
    size=t.size,rotation=t.rotation,flip_x=t.flip_x,states=v_states,active_state=t.active_state,
    player_allowed_states=coalesce(t.player_allowed_states,array[]::integer[]),tint=t.tint,
    tint_amount=t.tint_amount,opacity=t.opacity,vision_enabled=t.vision_enabled,
    vision_radius=t.vision_radius,name_hidden=t.name_hidden
  where id=t.library_item_id and room_id=v_room returning * into v_item;
  if not found then
    insert into public.token_library_items(room_id,folder_id,name,src_url,size,rotation,flip_x,states,active_state,
      player_allowed_states,tint,tint_amount,opacity,vision_enabled,vision_radius,name_hidden)
    values(v_room,p_folder_id,coalesce(nullif(t.name,''),'Token'),t.src_url,t.size,t.rotation,t.flip_x,v_states,
      t.active_state,coalesce(t.player_allowed_states,array[]::integer[]),t.tint,t.tint_amount,t.opacity,
      t.vision_enabled,t.vision_radius,t.name_hidden) returning * into v_item;
  end if;
  delete from public.tokens where id=p_token_id;
  return to_jsonb(v_item);
end;
$$;

create or replace function public.copy_token_state_assets(p_user_id uuid,p_source_token_id uuid,p_target_token_id uuid)
returns void language plpgsql security definer
set search_path to 'public','extensions'
as $$
declare v_room uuid; v_target_room uuid;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select s.room_id into v_room from public.tokens t join public.scenes s on s.id=t.scene_id where t.id=p_source_token_id;
  select s.room_id into v_target_room from public.tokens t join public.scenes s on s.id=t.scene_id where t.id=p_target_token_id;
  if v_room is null or v_room is distinct from v_target_room or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Sem permissão para duplicar estados';
  end if;
  insert into public.token_state_assets(token_id,state_index,asset_url)
  select p_target_token_id,state_index,asset_url from public.token_state_assets where token_id=p_source_token_id
  on conflict(token_id,state_index) do update set asset_url=excluded.asset_url;
end;
$$;

revoke all on function public.library_update_states(uuid,uuid,text[],integer,integer[]) from public,anon;
grant execute on function public.library_update_states(uuid,uuid,text[],integer,integer[]) to authenticated;
revoke all on function public.get_scene_token_states(uuid,uuid) from public,anon;
grant execute on function public.get_scene_token_states(uuid,uuid) to authenticated;
revoke all on function public.get_player_token_states(uuid,uuid) from public,anon;
grant execute on function public.get_player_token_states(uuid,uuid) to authenticated;
revoke all on function public.library_spawn(uuid,uuid,uuid,double precision,double precision) from public,anon;
grant execute on function public.library_spawn(uuid,uuid,uuid,double precision,double precision) to authenticated;
revoke all on function public.set_active_state(uuid,uuid,integer) from public,anon;
grant execute on function public.set_active_state(uuid,uuid,integer) to authenticated;
revoke all on function public.add_token_state(uuid,uuid,text) from public,anon;
grant execute on function public.add_token_state(uuid,uuid,text) to authenticated;
revoke all on function public.library_store_token(uuid,uuid,uuid) from public,anon;
grant execute on function public.library_store_token(uuid,uuid,uuid) to authenticated,anon;
revoke all on function public.copy_token_state_assets(uuid,uuid,uuid) from public,anon;
grant execute on function public.copy_token_state_assets(uuid,uuid,uuid) to authenticated;


create or replace function public.restore_token_state_assets(p_user_id uuid,p_token_id uuid,p_states jsonb)
returns void language plpgsql security definer
set search_path to 'public','extensions'
as $
declare v_room uuid; v_active integer; v_url text;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select s.room_id,t.active_state into v_room,v_active
  from public.tokens t join public.scenes s on s.id=t.scene_id where t.id=p_token_id;
  if v_room is null or not public._lib_is_room_master(p_user_id,v_room) then
    raise exception 'Somente o mestre pode restaurar estados';
  end if;
  if jsonb_typeof(coalesce(p_states,'[]'::jsonb))<>'array' then raise exception 'Lista de estados inválida'; end if;
  if jsonb_array_length(coalesce(p_states,'[]'::jsonb))>30 then raise exception 'Limite de estados excedido'; end if;
  delete from public.token_state_assets where token_id=p_token_id;
  insert into public.token_state_assets(token_id,state_index,asset_url)
  select p_token_id,x.state_index,x.asset_url
  from jsonb_to_recordset(coalesce(p_states,'[]'::jsonb)) as x(state_index integer,asset_url text)
  where x.state_index>0 and x.asset_url is not null and length(x.asset_url)<=4096;
  select asset_url into v_url from public.token_state_assets
  where token_id=p_token_id and state_index=v_active;
  update public.tokens set active_state_url=v_url where id=p_token_id;
end;
$;
revoke all on function public.restore_token_state_assets(uuid,uuid,jsonb) from public,anon;
grant execute on function public.restore_token_state_assets(uuid,uuid,jsonb) to authenticated;

create or replace function public.get_player_token_states(p_user_id uuid,p_scene_id uuid)
returns jsonb language plpgsql security definer
set search_path to 'public','extensions'
as $
declare v_room uuid;
begin
  if p_user_id is distinct from auth.uid() then raise exception 'Usuário inválido'; end if;
  select room_id into v_room from public.scenes where id=p_scene_id;
  if v_room is null or not exists(select 1 from public.room_members rm
    where rm.room_id=v_room and rm.user_id=p_user_id and rm.role<>'mestre') then
    raise exception 'Sem permissão para consultar estados';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('token_id',t.id,'state_index',a.state_index,'asset_url',a.asset_url)
    order by t.id,a.state_index) from public.tokens t
    join public.token_state_assets a on a.token_id=t.id
    where t.scene_id=p_scene_id and not coalesce(t.hidden,false)
      and a.state_index=any(coalesce(t.player_allowed_states,array[]::integer[]))
  ),'[]'::jsonb);
end;
$;
revoke all on function public.get_player_token_states(uuid,uuid) from public,anon;
grant execute on function public.get_player_token_states(uuid,uuid) to authenticated;

revoke all on function public.sync_token_to_library_item() from public,anon,authenticated;

commit;
