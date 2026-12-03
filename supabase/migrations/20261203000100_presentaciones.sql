-- =============================================================================
-- Warike POS — Presentaciones de producto (tamaños con precio propio, DECISIONS D-047)
-- =============================================================================
-- Un producto puede venderse en varias presentaciones (vaso, ½ litro, 1 litro; jarra…), cada una con
-- su precio con IGV. Si tiene presentaciones activas, el mozo elige una al pedirlo y el ítem guarda su
-- nombre en el snapshot de modificadores (grupo "Presentación"): así la comanda, el KDS y el
-- comprobante la muestran sin cambios.

create table public.producto_presentaciones (
  id uuid primary key default gen_random_uuid(),
  local_id uuid not null references public.locales (id),
  producto_id uuid not null,
  nombre text not null check (length(trim(nombre)) between 1 and 40),
  precio numeric(12, 2) not null check (precio >= 0 and precio <= 99999),
  orden smallint not null default 0,
  activa boolean not null default true,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (producto_id, nombre),
  foreign key (producto_id, local_id) references public.productos (id, local_id)
);
create index producto_presentaciones_producto_idx on public.producto_presentaciones (producto_id);

alter table public.producto_presentaciones enable row level security;
grant select on public.producto_presentaciones to authenticated;
grant insert (local_id, producto_id, nombre, precio, orden, activa) on public.producto_presentaciones to authenticated;
-- El precio solo cambia con cambiar_precio_presentacion (motivo y auditoría).
grant update (nombre, orden, activa) on public.producto_presentaciones to authenticated;
grant all on public.producto_presentaciones to service_role;
create policy producto_presentaciones_select on public.producto_presentaciones for select to authenticated
  using (local_id in (select app.locales_miembro()));
create policy producto_presentaciones_insert on public.producto_presentaciones for insert to authenticated
  with check (local_id in (select app.locales_con_permiso('gestionar_carta')));
create policy producto_presentaciones_update on public.producto_presentaciones for update to authenticated
  using (local_id in (select app.locales_con_permiso('gestionar_carta')))
  with check (local_id in (select app.locales_con_permiso('gestionar_carta')));

create trigger producto_presentaciones_updated_at before update on public.producto_presentaciones
  for each row execute function app.set_updated_at();
create trigger producto_presentaciones_sin_borrado before delete on public.producto_presentaciones
  for each row execute function app.prohibir_borrado();
create trigger auditoria after insert or update or delete on public.producto_presentaciones
  for each row execute function app.auditar_cambio();

alter publication supabase_realtime add table public.producto_presentaciones;

-- -----------------------------------------------------------------------------
-- Cambio de precio de una presentación: motivo obligatorio; queda en la auditoría.
-- -----------------------------------------------------------------------------
create or replace function public.cambiar_precio_presentacion(p_presentacion_id uuid, p_precio numeric, p_motivo text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p public.producto_presentaciones%rowtype;
  v_precio numeric := round(p_precio, 2);
begin
  select * into v_p from public.producto_presentaciones where id = p_presentacion_id for update;
  if not found then
    perform app.fallar(404, 'presentacion_no_encontrada', 'La presentación no existe');
  end if;
  perform app.exigir_permiso(v_p.local_id, 'modificar_precios');
  if v_precio is null or v_precio < 0 or v_precio > 99999 then
    perform app.fallar(400, 'precio_invalido', 'El precio debe estar entre 0 y 99 999');
  end if;
  if length(coalesce(trim(p_motivo), '')) < 3 then
    perform app.fallar(400, 'motivo_requerido', 'Indique el motivo del cambio de precio');
  end if;
  update public.producto_presentaciones set precio = v_precio where id = p_presentacion_id;
  return jsonb_build_object('presentacion_id', p_presentacion_id, 'precio_anterior', v_p.precio,
                            'precio_nuevo', v_precio, 'motivo', trim(p_motivo));
end;
$$;
revoke all on function public.cambiar_precio_presentacion(uuid, numeric, text) from public, anon;
grant execute on function public.cambiar_precio_presentacion(uuid, numeric, text) to authenticated;

-- -----------------------------------------------------------------------------
-- agregar_items: igual que en la fase 1 y, si el producto tiene presentaciones, exige
-- `presentacion_id` y cobra su precio (más los recargos de los modificadores).
-- -----------------------------------------------------------------------------
create or replace function public.agregar_items(
  p_orden_id uuid,
  p_items jsonb,
  p_client_mutation_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_previo jsonb := app.inicio_mutacion(p_client_mutation_id);
  v_orden public.ordenes;
  v_item jsonb;
  v_producto public.productos%rowtype;
  v_presentacion public.producto_presentaciones%rowtype;
  v_cantidad numeric;
  v_cuenta integer;
  v_nota text;
  v_mods jsonb;
  v_snapshot jsonb;
  v_precio numeric;
  v_estacion uuid;
  v_ids jsonb := '[]'::jsonb;
  v_id uuid;
begin
  if v_previo is not null then
    return v_previo;
  end if;

  v_orden := app.orden_editable(p_orden_id, 'tomar_pedido');

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    perform app.fallar(400, 'sin_items', 'Agregue al menos un ítem');
  end if;
  if jsonb_array_length(p_items) > 100 then
    perform app.fallar(400, 'demasiados_items', 'Máximo 100 ítems por envío');
  end if;

  for v_item in select * from jsonb_array_elements(p_items) loop
    select * into v_producto from public.productos
    where id = (v_item ->> 'producto_id')::uuid and local_id = v_orden.local_id;
    if not found or not v_producto.activo then
      perform app.fallar(404, 'producto_no_encontrado', 'El producto no existe en este local');
    end if;
    if not v_producto.disponible then
      perform app.fallar(409, 'producto_agotado', format('"%s" está agotado', v_producto.nombre));
    end if;

    v_cantidad := coalesce((v_item ->> 'cantidad')::numeric, 1);
    if v_cantidad <= 0 or v_cantidad > 999 or v_cantidad <> round(v_cantidad, 2) then
      perform app.fallar(400, 'cantidad_invalida', 'La cantidad debe estar entre 0,01 y 999');
    end if;
    v_cuenta := coalesce((v_item ->> 'cuenta_split')::integer, 1);
    if v_cuenta < 1 or v_cuenta > 50 then
      perform app.fallar(400, 'cuenta_invalida', 'El número de cuenta debe estar entre 1 y 50');
    end if;
    v_nota := nullif(trim(v_item ->> 'nota'), '');
    if length(v_nota) > 200 then
      perform app.fallar(400, 'nota_muy_larga', 'La nota admite hasta 200 caracteres');
    end if;

    v_mods := app.validar_modificadores(v_producto, v_item -> 'modificadores', v_orden.fecha_operativa);
    v_snapshot := v_mods -> 'snapshot';

    if exists (select 1 from public.producto_presentaciones where producto_id = v_producto.id and activa) then
      select * into v_presentacion from public.producto_presentaciones
      where id = nullif(v_item ->> 'presentacion_id', '')::uuid and producto_id = v_producto.id and activa;
      if not found then
        perform app.fallar(400, 'presentacion_requerida',
          format('Elija la presentación de "%s" (vaso, jarra…)', v_producto.nombre));
      end if;
      v_precio := v_presentacion.precio + (v_mods ->> 'recargo')::numeric;
      v_snapshot := jsonb_build_array(jsonb_build_object(
        'grupo', 'Presentación', 'nombre', v_presentacion.nombre, 'precio_extra', 0,
        'presentacion_id', v_presentacion.id
      )) || v_snapshot;
    elsif nullif(v_item ->> 'presentacion_id', '') is not null then
      perform app.fallar(400, 'presentacion_invalida', format('"%s" no tiene presentaciones', v_producto.nombre));
    else
      v_precio := app.precio_vigente(v_producto.id, v_orden.fecha_operativa) + (v_mods ->> 'recargo')::numeric;
    end if;

    v_estacion := coalesce(
      v_producto.estacion_produccion_id,
      (select c.estacion_produccion_id_default from public.categorias c where c.id = v_producto.categoria_id)
    );

    insert into public.orden_items (
      local_id, orden_id, producto_id, nombre_snapshot, cantidad, precio_unitario_snapshot, modificadores,
      nota, total_linea, cuenta_split, estacion_produccion_id
    ) values (
      v_orden.local_id, v_orden.id, v_producto.id, v_producto.nombre, v_cantidad, v_precio, v_snapshot,
      v_nota, round(v_precio * v_cantidad, 2), v_cuenta, v_estacion
    ) returning id into v_id;
    v_ids := v_ids || to_jsonb(v_id);
  end loop;

  perform app.reabrir_si_precuenta(v_orden);
  perform app.recalcular_orden(v_orden.id);

  return app.registrar_mutacion(p_client_mutation_id, v_orden.local_id, 'agregar_items',
    jsonb_build_object('orden_id', p_orden_id, 'items', p_items),
    jsonb_build_object('orden_id', v_orden.id, 'item_ids', v_ids));
end;
$$;
revoke all on function public.agregar_items(uuid, jsonb, uuid) from public, anon;
grant execute on function public.agregar_items(uuid, jsonb, uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- importar_carta con presentaciones: varias filas con el mismo código (o nombre) y una columna
-- "presentacion" distinta (Vaso, ½ litro, Jarra…) forman un solo producto con sus precios.
-- -----------------------------------------------------------------------------
create or replace function public.importar_carta(
  p_local_id uuid,
  p_filas jsonb,
  p_motivo text,
  p_simular boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_fila jsonb;
  v_num integer;
  v_codigo text;
  v_nombre text;
  v_categoria text;
  v_estacion text;
  v_descripcion text;
  v_precio numeric;
  v_disponible boolean;
  v_estacion_id uuid;
  v_categoria_id uuid;
  v_producto public.productos%rowtype;
  v_coincidencias integer;
  v_errores jsonb := '[]'::jsonb;
  v_codigos text[] := array[]::text[];
  v_nombres text[] := array[]::text[];
  v_nuevos integer := 0;
  v_actualizados integer := 0;
  v_precios integer := 0;
  v_categorias_nuevas text[] := array[]::text[];
  v_motivo text := nullif(trim(p_motivo), '');
  v_resumen jsonb;
  -- Filas agrupadas: las de un mismo producto con presentaciones se juntan en una sola.
  v_filas jsonb;
  v_pres jsonb;
  v_pres_nombre text;
  v_pres_precio numeric;
  v_actual numeric;
  v_producto_id uuid;
  v_presentaciones integer := 0;
  v_nombres_pres text[];
begin
  perform app.exigir_permiso(p_local_id, 'gestionar_carta');
  if p_filas is null or jsonb_typeof(p_filas) <> 'array' or jsonb_array_length(p_filas) = 0 then
    perform app.fallar(400, 'sin_filas', 'El archivo no tiene productos');
  end if;
  if jsonb_array_length(p_filas) > 1000 then
    perform app.fallar(400, 'demasiadas_filas', 'Cargue como máximo 1000 productos por archivo');
  end if;

  -- 0. Presentaciones: filas con el mismo código (o nombre) y una presentación distinta son un solo
  --    producto; su precio de carta es el de la presentación más barata.
  with f as (
    select value as v, ordinality as n from jsonb_array_elements(p_filas) with ordinality
  ),
  k as (
    select v, n,
           coalesce(nullif(trim(v ->> 'codigo'), ''), lower(nullif(trim(v ->> 'nombre'), ''))) as clave,
           nullif(trim(v ->> 'presentacion'), '') as pres
    from f
  )
  select coalesce(jsonb_agg(fila order by orden), '[]'::jsonb) into v_filas
  from (
    select n as orden, v as fila
    from k
    where k.clave is null or not exists (select 1 from k k2 where k2.clave = k.clave and k2.pres is not null)
    union all
    select min(n),
           (array_agg(v order by n))[1]
           || jsonb_build_object(
                'precio', min(case when v ->> 'precio' ~ '^[0-9]+(\.[0-9]+)?$' then (v ->> 'precio')::numeric end),
                'presentaciones', jsonb_agg(jsonb_build_object('nombre', pres, 'precio', v -> 'precio',
                                                               'fila', v -> 'fila') order by n),
                'mezcla', count(*) filter (where pres is null) > 0
              )
    from k
    where k.clave is not null and exists (select 1 from k k2 where k2.clave = k.clave and k2.pres is not null)
    group by clave
  ) x;

  -- 1. Validación de todas las filas, sin escribir nada.
  for v_fila in select value from jsonb_array_elements(v_filas) loop
    v_num := coalesce((v_fila ->> 'fila')::integer, 0);
    v_codigo := nullif(trim(v_fila ->> 'codigo'), '');
    v_nombre := nullif(trim(v_fila ->> 'nombre'), '');
    v_categoria := nullif(trim(v_fila ->> 'categoria'), '');
    v_estacion := nullif(trim(v_fila ->> 'estacion'), '');
    begin
      v_precio := round((v_fila ->> 'precio')::numeric, 2);
    exception when others then
      v_precio := null;
    end;

    if v_nombre is null or length(v_nombre) > 120 then
      v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'Falta el nombre o pasa de 120 caracteres');
    end if;
    if v_categoria is null then
      v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'Falta la categoría');
    end if;
    if v_precio is null or v_precio < 0 or v_precio > 99999 then
      v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'El precio debe ser un número entre 0 y 99 999');
    end if;
    if v_codigo is not null then
      if v_codigo = any (v_codigos) then
        v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'El código ' || v_codigo || ' se repite en el archivo');
      end if;
      v_codigos := v_codigos || v_codigo;
    elsif v_nombre is not null then
      if lower(v_nombre) = any (v_nombres) then
        v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'El producto ' || v_nombre || ' se repite en el archivo');
      end if;
      v_nombres := v_nombres || lower(v_nombre);
      select count(*) into v_coincidencias
      from public.productos
      where local_id = p_local_id and lower(nombre) = lower(v_nombre);
      if v_coincidencias > 1 then
        v_errores := v_errores || jsonb_build_object('fila', v_num, 'error',
          'Hay varios productos llamados ' || v_nombre || ': indique el código');
      end if;
    end if;
    if coalesce((v_fila ->> 'mezcla')::boolean, false) then
      v_errores := v_errores || jsonb_build_object('fila', v_num, 'error',
        'El producto ' || coalesce(v_nombre, '') || ' tiene filas con y sin presentación');
    end if;
    v_nombres_pres := array[]::text[];
    for v_pres in select value from jsonb_array_elements(coalesce(v_fila -> 'presentaciones', '[]'::jsonb)) loop
      v_pres_nombre := v_pres ->> 'nombre';
      if length(v_pres_nombre) > 40 then
        v_errores := v_errores || jsonb_build_object('fila', (v_pres ->> 'fila')::int, 'error',
          'La presentación pasa de 40 caracteres');
      end if;
      if lower(v_pres_nombre) = any (v_nombres_pres) then
        v_errores := v_errores || jsonb_build_object('fila', (v_pres ->> 'fila')::int, 'error',
          'La presentación ' || v_pres_nombre || ' se repite');
      end if;
      v_nombres_pres := v_nombres_pres || lower(v_pres_nombre);
      if v_pres ->> 'precio' !~ '^[0-9]+(\.[0-9]+)?$' or (v_pres ->> 'precio')::numeric > 99999 then
        v_errores := v_errores || jsonb_build_object('fila', (v_pres ->> 'fila')::int, 'error',
          'El precio debe ser un número entre 0 y 99 999');
      end if;
    end loop;
    if v_estacion is not null and not exists (
      select 1 from public.estaciones_produccion
      where local_id = p_local_id and lower(nombre) = lower(v_estacion)
    ) then
      v_errores := v_errores || jsonb_build_object('fila', v_num, 'error', 'La estación ' || v_estacion || ' no existe');
    end if;
  end loop;

  if jsonb_array_length(v_errores) > 0 then
    return jsonb_build_object('ok', false, 'errores', v_errores);
  end if;

  -- 2. Escritura. En simulación se deshace al final con una excepción capturada.
  begin
    perform set_config('warike.motivo_cambio_precio', 'Carga masiva: ' || coalesce(v_motivo, 'sin motivo'), true);

    for v_fila in select value from jsonb_array_elements(v_filas) loop
      v_num := (v_fila ->> 'fila')::integer;
      v_codigo := nullif(trim(v_fila ->> 'codigo'), '');
      v_nombre := trim(v_fila ->> 'nombre');
      v_categoria := trim(v_fila ->> 'categoria');
      v_estacion := nullif(trim(v_fila ->> 'estacion'), '');
      v_descripcion := nullif(trim(v_fila ->> 'descripcion'), '');
      v_precio := round((v_fila ->> 'precio')::numeric, 2);
      v_disponible := (v_fila ->> 'disponible')::boolean;

      select id into v_categoria_id
      from public.categorias
      where local_id = p_local_id and lower(nombre) = lower(v_categoria);
      if v_categoria_id is null then
        insert into public.categorias (local_id, nombre, orden)
        values (
          p_local_id,
          v_categoria,
          coalesce((select max(orden) from public.categorias where local_id = p_local_id), 0) + 1
        )
        returning id into v_categoria_id;
        v_categorias_nuevas := v_categorias_nuevas || v_categoria;
      end if;

      v_estacion_id := null;
      if v_estacion is not null then
        select id into v_estacion_id
        from public.estaciones_produccion
        where local_id = p_local_id and lower(nombre) = lower(v_estacion);
      end if;

      if v_codigo is not null then
        select * into v_producto from public.productos
        where local_id = p_local_id and codigo = v_codigo
        for update;
      else
        select * into v_producto from public.productos
        where local_id = p_local_id and lower(nombre) = lower(v_nombre)
        for update;
      end if;

      if v_producto.id is null then
        insert into public.productos (local_id, categoria_id, codigo, nombre, descripcion, precio,
                                      estacion_produccion_id, disponible)
        values (
          p_local_id, v_categoria_id, v_codigo, v_nombre, v_descripcion, v_precio,
          coalesce(v_estacion_id,
                   (select estacion_produccion_id_default from public.categorias where id = v_categoria_id)),
          coalesce(v_disponible, true)
        )
        returning id into v_producto_id;
        v_nuevos := v_nuevos + 1;
      else
        if v_producto.precio <> v_precio then
          if not app.tiene_permiso(p_local_id, 'modificar_precios') then
            perform app.fallar(403, 'sin_permiso', 'No tiene permiso para cambiar precios (fila ' || v_num || ')');
          end if;
          if v_motivo is null or length(v_motivo) < 3 then
            perform app.fallar(400, 'motivo_requerido', 'Indique el motivo: el archivo cambia precios');
          end if;
          v_precios := v_precios + 1;
        end if;
        update public.productos
        set nombre = v_nombre,
            categoria_id = v_categoria_id,
            descripcion = coalesce(v_descripcion, descripcion),
            precio = v_precio,
            estacion_produccion_id = coalesce(v_estacion_id, estacion_produccion_id),
            disponible = coalesce(v_disponible, disponible),
            activo = true
        where id = v_producto.id;
        v_producto_id := v_producto.id;
        v_actualizados := v_actualizados + 1;
      end if;
      v_producto := null;

      -- Presentaciones: se agregan o se actualiza su precio; las que no vienen en el archivo quedan igual.
      for v_pres in select value from jsonb_array_elements(coalesce(v_fila -> 'presentaciones', '[]'::jsonb)) loop
        v_pres_nombre := trim(v_pres ->> 'nombre');
        v_pres_precio := round((v_pres ->> 'precio')::numeric, 2);
        select precio into v_actual from public.producto_presentaciones
        where producto_id = v_producto_id and lower(nombre) = lower(v_pres_nombre);
        if found then
          if v_actual <> v_pres_precio then
            if not app.tiene_permiso(p_local_id, 'modificar_precios') then
              perform app.fallar(403, 'sin_permiso', 'No tiene permiso para cambiar precios (fila ' || (v_pres ->> 'fila') || ')');
            end if;
            if v_motivo is null or length(v_motivo) < 3 then
              perform app.fallar(400, 'motivo_requerido', 'Indique el motivo: el archivo cambia precios');
            end if;
            v_precios := v_precios + 1;
          end if;
          update public.producto_presentaciones
          set precio = v_pres_precio, activa = true,
              orden = (select count(*) from jsonb_array_elements(v_fila -> 'presentaciones') e
                       where (e.value ->> 'fila')::int <= (v_pres ->> 'fila')::int)
          where producto_id = v_producto_id and lower(nombre) = lower(v_pres_nombre);
        else
          insert into public.producto_presentaciones (local_id, producto_id, nombre, precio, orden)
          values (p_local_id, v_producto_id, v_pres_nombre, v_pres_precio,
                  (select count(*) from jsonb_array_elements(v_fila -> 'presentaciones') e
                   where (e.value ->> 'fila')::int <= (v_pres ->> 'fila')::int));
          v_presentaciones := v_presentaciones + 1;
        end if;
      end loop;
      v_producto_id := null;
    end loop;

    perform set_config('warike.motivo_cambio_precio', '', true);
    v_resumen := jsonb_build_object(
      'ok', true,
      'simulado', p_simular,
      'nuevos', v_nuevos,
      'actualizados', v_actualizados,
      'precios_cambiados', v_precios,
      'presentaciones_nuevas', v_presentaciones,
      'categorias_nuevas', to_jsonb(v_categorias_nuevas)
    );
    if p_simular then
      raise exception using errcode = 'PT299', message = 'simulacion';
    end if;
  exception
    when sqlstate 'PT299' then
      perform set_config('warike.motivo_cambio_precio', '', true);
      return v_resumen;
  end;

  return v_resumen;
end;
$$;
revoke all on function public.importar_carta(uuid, jsonb, text, boolean) from public, anon;
grant execute on function public.importar_carta(uuid, jsonb, text, boolean) to authenticated;
