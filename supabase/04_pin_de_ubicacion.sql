-- =====================================================================
-- Emprende con Gold Mills · Migración 4
-- Pin de ubicación: el cliente marca en el mapa el punto exacto de entrega.
-- Se guarda en clientes (lat, lng) y cada pedido copia el punto del momento.
-- Las vistas traen un enlace de Google Maps listo para abrir.
-- =====================================================================

alter table public.clientes add column if not exists lat numeric(9,6);
alter table public.clientes add column if not exists lng numeric(9,6);
alter table public.clientes add column if not exists ubicacion_actualizada timestamptz;
alter table public.pedidos  add column if not exists lat numeric(9,6);
alter table public.pedidos  add column if not exists lng numeric(9,6);

-- El punto debe caer dentro de Panamá (o no venir)
create or replace function public._punto_valido(p_lat numeric, p_lng numeric)
returns boolean language sql immutable set search_path = public as $$
  select (p_lat is null and p_lng is null)
      or (p_lat between 7.0 and 9.8 and p_lng between -83.2 and -77.0)
$$;
revoke all on function public._punto_valido(numeric, numeric) from public, anon, authenticated;

-- Ficha del cliente: ahora con su punto
create or replace function public._cliente_json(p_id uuid)
returns json language sql stable security definer set search_path = public, extensions as $$
  select json_build_object(
    'id', c.id, 'token', c.token, 'nombre', c.nombre, 'negocio', c.negocio, 'celular', c.celular,
    'localidad_id', c.localidad_id, 'barrio', c.barrio,
    'localidad', l.nombre,
    'zona', z.codigo, 'zona_nombre', z.nombre, 'dias', z.dias,
    'lat', c.lat, 'lng', c.lng,
    'ultimo_pedido', _ultimo_pedido_de(c.id))
  from clientes c
  left join localidades l on l.id = c.localidad_id
  left join zonas z on z.codigo = coalesce(c.zona, l.zona)
  where c.id = p_id
$$;
revoke all on function public._cliente_json(uuid) from public, anon, authenticated;

-- Crear cuenta con zona y pin
drop function if exists public.ingresar_cliente(text, text, text, text, text);
create or replace function public.ingresar_cliente(
  p_nombre text, p_negocio text, p_celular text, p_localidad text, p_barrio text,
  p_lat numeric default null, p_lng numeric default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare c clientes; v_cel text := regexp_replace(coalesce(p_celular,''), '\D', '', 'g'); v_nuevo boolean := false;
        v_loc text := nullif(trim(coalesce(p_localidad,'')), ''); v_barrio text := nullif(left(trim(coalesce(p_barrio,'')), 120), '');
        v_lat numeric := round(p_lat, 6); v_lng numeric := round(p_lng, 6);
begin
  if v_cel !~ '^6[0-9]{7}$' then raise exception 'celular_invalido'; end if;
  if v_loc is not null and not exists (select 1 from localidades where id = v_loc) then raise exception 'localidad_invalida'; end if;
  if (v_lat is null) <> (v_lng is null) or not _punto_valido(v_lat, v_lng) then raise exception 'ubicacion_invalida'; end if;
  select * into c from clientes where celular = v_cel;
  if found then
    update clientes
       set ultimo_acceso = now(),
           negocio = coalesce(negocio, nullif(trim(p_negocio), '')),
           localidad_id = coalesce(localidad_id, v_loc),
           barrio = coalesce(barrio, v_barrio),
           lat = coalesce(lat, v_lat),
           lng = coalesce(lng, v_lng),
           ubicacion_actualizada = case when lat is null and v_lat is not null then now() else ubicacion_actualizada end
     where id = c.id returning * into c;
  else
    if length(trim(coalesce(p_nombre,''))) < 2 then raise exception 'nombre_invalido'; end if;
    insert into clientes (nombre, negocio, celular, localidad_id, barrio, lat, lng, ubicacion_actualizada)
    values (trim(p_nombre), nullif(trim(p_negocio), ''), v_cel, v_loc, v_barrio, v_lat, v_lng,
            case when v_lat is not null then now() end)
    returning * into c;
    v_nuevo := true;
  end if;
  return (_cliente_json(c.id)::jsonb || jsonb_build_object('nuevo', v_nuevo))::json;
end $$;

-- Cambiar zona y/o mover el pin desde "Mis compras"
drop function if exists public.actualizar_zona(uuid, text, text);
create or replace function public.actualizar_zona(
  p_token uuid, p_localidad text, p_barrio text, p_lat numeric default null, p_lng numeric default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare c clientes; v_lat numeric := round(p_lat, 6); v_lng numeric := round(p_lng, 6);
begin
  if not exists (select 1 from localidades where id = p_localidad) then raise exception 'localidad_invalida'; end if;
  if (v_lat is null) <> (v_lng is null) or not _punto_valido(v_lat, v_lng) then raise exception 'ubicacion_invalida'; end if;
  update clientes
     set localidad_id = p_localidad,
         barrio = nullif(left(trim(coalesce(p_barrio,'')), 120), ''),
         lat = coalesce(v_lat, lat),
         lng = coalesce(v_lng, lng),
         ubicacion_actualizada = case when v_lat is not null then now() else ubicacion_actualizada end,
         ultimo_acceso = now()
   where token = p_token returning * into c;
  if c.id is null then raise exception 'cuenta_no_encontrada'; end if;
  return (_cliente_json(c.id)::jsonb || jsonb_build_object('nuevo', false))::json;
end $$;

-- Pedido: copia el pin del cliente en el momento del pedido
create or replace function public.enviar_pedido(
  p_token uuid, p_nombre text, p_celular text, p_items jsonb, p_total numeric, p_consultar int,
  p_localidad text default null, p_barrio text default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare c clientes; v_cel text := regexp_replace(coalesce(p_celular,''), '\D', '', 'g');
        v_id bigint; v_token uuid := null; v_loc text := nullif(trim(coalesce(p_localidad,'')), '');
        v_barrio text := nullif(left(trim(coalesce(p_barrio,'')), 120), '');
        l localidades; z zonas;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 120 then
    raise exception 'pedido_invalido';
  end if;
  if length(trim(coalesce(p_nombre,''))) < 2 then raise exception 'nombre_invalido'; end if;
  if v_loc is not null and not exists (select 1 from localidades where id = v_loc) then v_loc := null; end if;

  if p_token is not null then select * into c from clientes where token = p_token; end if;
  if c.id is null and v_cel ~ '^6[0-9]{7}$' then
    select * into c from clientes where celular = v_cel;
    if c.id is null then
      insert into clientes (nombre, celular, localidad_id, barrio)
      values (split_part(trim(p_nombre), ' – ', 1), v_cel, v_loc, v_barrio) returning * into c;
    end if;
    v_token := c.token;
  end if;
  if c.id is not null and c.localidad_id is null and v_loc is not null then
    update clientes set localidad_id = v_loc, barrio = coalesce(barrio, v_barrio) where id = c.id returning * into c;
  end if;

  select * into l from localidades where id = coalesce(c.localidad_id, v_loc);
  select * into z from zonas where codigo = coalesce(c.zona, l.zona);

  insert into pedidos (cliente_id, nombre, celular, items, total, productos_por_consultar, zona, localidad, dia_entrega, lat, lng)
  values (c.id, trim(p_nombre), coalesce(c.celular, nullif(v_cel, '')), p_items, round(coalesce(p_total, 0), 2), coalesce(p_consultar, 0),
          z.codigo,
          case when l.id is null then null else l.nombre || coalesce(' · ' || coalesce(c.barrio, v_barrio), '') end,
          z.dias, c.lat, c.lng)
  returning id into v_id;

  if c.id is not null then update clientes set ultimo_acceso = now() where id = c.id; end if;

  return json_build_object('pedido_id', v_id, 'vinculado', c.id is not null,
    'token', v_token, 'nombre', c.nombre, 'negocio', c.negocio, 'celular', c.celular,
    'zona', z.codigo, 'zona_nombre', z.nombre, 'dias', z.dias);
end $$;

grant execute on function public.ingresar_cliente(text, text, text, text, text, numeric, numeric) to anon, authenticated;
grant execute on function public.actualizar_zona(uuid, text, text, numeric, numeric) to anon, authenticated;
grant execute on function public.enviar_pedido(uuid, text, text, jsonb, numeric, int, text, text) to anon, authenticated;

-- Vistas (solo panel de Supabase): enlace al punto en Google Maps
create or replace view public.v_clientes with (security_invoker = true) as
  select c.nombre, c.negocio, c.celular, l.distrito, l.nombre as localidad, c.barrio,
         coalesce(z.nombre, 'Sin zona') as zona, z.dias as dia_entrega,
         count(p.id) as pedidos, coalesce(sum(p.total), 0) as total_pedido,
         max(p.creado_en) at time zone 'America/Panama' as ultimo_pedido,
         c.creado_en at time zone 'America/Panama' as registrado,
         c.lat, c.lng,
         case when c.lat is not null then 'https://maps.google.com/?q=' || c.lat || ',' || c.lng end as mapa
  from clientes c
  left join localidades l on l.id = c.localidad_id
  left join zonas z on z.codigo = coalesce(c.zona, l.zona)
  left join pedidos p on p.cliente_id = c.id and p.estado <> 'cancelado'
  group by c.id, l.distrito, l.nombre, l.orden, z.nombre, z.dias, z.orden
  order by z.orden nulls last, l.orden, c.nombre;

create or replace view public.v_pedidos with (security_invoker = true) as
  select p.id, p.creado_en at time zone 'America/Panama' as fecha_panama,
         coalesce(z.nombre, 'Sin zona') as zona, p.dia_entrega, p.localidad,
         p.nombre, c.negocio, p.celular,
         jsonb_array_length(p.items) as referencias, p.total, p.productos_por_consultar, p.estado,
         case when p.lat is not null then 'https://maps.google.com/?q=' || p.lat || ',' || p.lng end as mapa
  from pedidos p
  left join clientes c on c.id = p.cliente_id
  left join zonas z on z.codigo = p.zona
  order by p.creado_en desc;

revoke all on public.v_pedidos, public.v_clientes from anon, authenticated;
