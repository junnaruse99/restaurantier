-- Presentaciones de producto: carga desde la plantilla y pedido con tamaño (DECISIONS D-047).
begin;
\ir _helpers.psql
\ir _salon.psql
select plan(16);

select pg_temp.crear_salon_prueba();
select pg_temp.guardar('local', 'e2000000-0000-4000-8000-00000000000a');

create function pg_temp.importar(p_filas jsonb, p_motivo text default null)
returns jsonb
language sql
as $$ select public.importar_carta(pg_temp.id('local'), p_filas, p_motivo, false) $$;

-- ---------------------------------------------------------------------------
-- Carga: varias filas con el mismo código forman un producto con presentaciones
-- ---------------------------------------------------------------------------
select pg_temp.como('admin');
select is(
  pg_temp.importar('[{"fila":2,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":4,"presentacion":"Vaso"},
                     {"fila":3,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":13,"presentacion":"Jarra"},
                     {"fila":4,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":3,"presentacion":"Vaso"}]') -> 'errores',
  '[{"fila":4,"error":"La presentación Vaso se repite"}]'::jsonb, 'una presentación no se repite');
select is(
  pg_temp.importar('[{"fila":2,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":4,"presentacion":"Vaso"},
                     {"fila":3,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":13}]') -> 'errores' -> 0 ->> 'error',
  'El producto Chicha tiene filas con y sin presentación', 'no se mezclan filas con y sin presentación');
select is(
  (pg_temp.importar('[{"fila":2,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":4,"presentacion":"Vaso"},
                      {"fila":3,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":7,"presentacion":"½ litro"},
                      {"fila":4,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":13,"presentacion":"Jarra"}]')
   - 'categorias_nuevas'),
  '{"ok":true,"simulado":false,"nuevos":1,"actualizados":0,"precios_cambiados":0,"presentaciones_nuevas":3}'::jsonb,
  'crea un producto con tres presentaciones');
select pg_temp.como_postgres();
select pg_temp.guardar('chicha_ref', (select id from public.productos where codigo = 'REF'));
select is((select precio from public.productos where id = pg_temp.id('chicha_ref')), 4.00::numeric(12, 2),
  'el precio de carta es el de la presentación más barata');
select results_eq(
  $$ select nombre, precio, orden from public.producto_presentaciones where producto_id = pg_temp.id('chicha_ref') order by orden $$,
  $$ values ('Vaso', 4.00::numeric(12, 2), 1::smallint), ('½ litro', 7.00, 2::smallint), ('Jarra', 13.00, 3::smallint) $$,
  'con su precio y en el orden del archivo');

select pg_temp.como('admin');
select is(pg_temp.error_de($$ select pg_temp.importar(
    '[{"fila":2,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":4,"presentacion":"Vaso"},
      {"fila":3,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":14,"presentacion":"Jarra"}]') $$),
  'PT400:motivo_requerido', 'cambiar el precio de una presentación exige motivo');
select is((pg_temp.importar(
    '[{"fila":2,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":4,"presentacion":"Vaso"},
      {"fila":3,"codigo":"REF","nombre":"Chicha","categoria":"Bebidas","precio":14,"presentacion":"Jarra"}]',
    'Alza de precios') ->> 'precios_cambiados')::int, 1, 'y con motivo se actualiza');
select pg_temp.como_postgres();
select is((select precio from public.producto_presentaciones where producto_id = pg_temp.id('chicha_ref') and nombre = 'Jarra'),
  14.00::numeric(12, 2), 'la jarra queda en S/ 14');
select is((select count(*) from public.producto_presentaciones where producto_id = pg_temp.id('chicha_ref')), 3::bigint,
  'la presentación que no vino en el archivo se mantiene');
select pg_temp.guardar('jarra', (select id from public.producto_presentaciones where producto_id = pg_temp.id('chicha_ref') and nombre = 'Jarra'));

-- ---------------------------------------------------------------------------
-- Pedido: el mozo elige la presentación y se cobra su precio
-- ---------------------------------------------------------------------------
select pg_temp.como('mozo');
select pg_temp.guardar('o1', (public.abrir_orden(pg_temp.id('A1'), 2) ->> 'orden_id')::uuid);
select is(pg_temp.error_de($$ select public.agregar_items(pg_temp.id('o1'),
    jsonb_build_array(jsonb_build_object('producto_id', pg_temp.id('chicha_ref')))) $$),
  'PT400:presentacion_requerida', 'un producto con presentaciones exige elegir una');
select is(pg_temp.error_de($$ select public.agregar_items(pg_temp.id('o1'),
    jsonb_build_array(jsonb_build_object('producto_id', pg_temp.id('lomo'), 'presentacion_id', pg_temp.id('jarra'),
      'modificadores', '[{"grupo":"Término","nombre":"Jugoso"}]'::jsonb))) $$),
  'PT400:presentacion_invalida', 'la presentación debe ser del producto');
select lives_ok($$ select public.agregar_items(pg_temp.id('o1'),
    jsonb_build_array(jsonb_build_object('producto_id', pg_temp.id('chicha_ref'), 'presentacion_id', pg_temp.id('jarra'),
      'cantidad', 2))) $$, 'pide dos jarras');
select pg_temp.como_postgres();
select results_eq(
  $$ select precio_unitario_snapshot, total_linea, modificadores -> 0 ->> 'nombre' from public.orden_items
     where orden_id = pg_temp.id('o1') $$,
  $$ values (14.00::numeric(14, 6), 28.00::numeric(12, 2), 'Jarra') $$,
  'cobra el precio de la jarra y guarda la presentación en el ítem');

-- Cambio de precio con motivo (RPC)
select pg_temp.como('mozo');
select is(pg_temp.error_de($$ select public.cambiar_precio_presentacion(pg_temp.id('jarra'), 15, 'Alza') $$),
  'PT403:sin_permiso', 'el mozo no cambia precios');
select pg_temp.como('admin');
select is(pg_temp.error_de($$ select public.cambiar_precio_presentacion(pg_temp.id('jarra'), 15, '') $$),
  'PT400:motivo_requerido', 'el cambio exige motivo');
select is((public.cambiar_precio_presentacion(pg_temp.id('jarra'), 15, 'Alza de insumos') ->> 'precio_nuevo')::numeric,
  15.00, 'el admin cambia el precio de la jarra');

select * from finish();
rollback;
