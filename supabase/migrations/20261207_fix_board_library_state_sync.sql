create or replace function public.sync_token_to_library_item()
returns trigger language plpgsql security definer
set search_path=public,extensions
as $$
declare v_states text[];
begin
 if new.library_item_id is not null then
  select coalesce(array_agg(a.asset_url order by a.state_index),array[]::text[]) into v_states
  from public.token_state_assets a where a.token_id=new.id;
  update public.token_library_items set
   name=coalesce(nullif(new.name,''),name),src_url=new.src_url,size=new.size,rotation=new.rotation,flip_x=new.flip_x,
   states=v_states,active_state=new.active_state,player_allowed_states=coalesce(new.player_allowed_states,array[]::integer[]),
   tint=new.tint,tint_amount=new.tint_amount,opacity=new.opacity,vision_enabled=new.vision_enabled,
   vision_radius=new.vision_radius,name_hidden=new.name_hidden
  where id=new.library_item_id;
 end if;
 return new;
end;
$$;
drop trigger if exists trg_sync_token_to_library_item on public.tokens;
create trigger trg_sync_token_to_library_item
after update of name,src_url,size,rotation,flip_x,active_state,active_state_url,player_allowed_states,tint,tint_amount,opacity,vision_enabled,vision_radius,name_hidden
on public.tokens for each row when(new.library_item_id is not null)
execute function public.sync_token_to_library_item();
