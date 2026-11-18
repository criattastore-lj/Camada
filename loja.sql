-- Camada Operações — Loja online (site público da Criatta)
-- Rode DEPOIS do schema.sql: SQL Editor do Supabase → cole tudo → Run. Pode rodar de novo sem perder dados.
--
-- O que este arquivo faz:
-- 1) site_catalogo(): entrega para o site só o catálogo que o Camada publicou
--    (departamentos, produtos ligados, preços de venda e cores). Custos, margens e dados internos não saem do banco.
-- 2) site_pedido(p): registra o pedido do carrinho ou o projeto (pedido de orçamento) como encomenda no Camada,
--    com número do pedido. Os preços são conferidos aqui no banco, a partir do catálogo publicado,
--    e há um limite de envios para evitar abuso.

-- Número dos pedidos do site (#1001, #1002…)
create sequence if not exists public.site_pedido_seq start 1001;

-- 1) Catálogo publicado (o Camada grava o documento 'site_public' sempre que algo muda na Loja online)
create or replace function public.site_catalogo() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce((select data from public.docs where id = 'site_public' and coll = 'site'), '{}'::jsonb);
$$;

-- 2) Pedido do carrinho ou projeto para orçamento
create or replace function public.site_pedido(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  cat jsonb;
  kind text;
  client text;
  phone text;
  city text;
  deliv text;
  address text;
  notes text;
  now_ms bigint := (extract(epoch from clock_timestamp()) * 1000)::bigint;
  n bigint;
  oid text;
  items jsonb := '[]'::jsonb;
  lines text := '';
  total numeric := 0;
  it jsonb;
  prod jsonb;
  q int;
  unit numeric;
  price numeric;
  promo numeric;
  colors jsonb;
  cname text;
  proj jsonb;
  full_notes text;
  msg text;
  brl text;
begin
  if p is null or jsonb_typeof(p) <> 'object' then raise exception 'Pedido inválido.'; end if;
  if coalesce(p->>'hp', '') <> '' then raise exception 'Pedido recusado.'; end if;   -- campo invisível contra robôs

  kind := coalesce(nullif(p->>'kind', ''), 'pedido');
  if kind not in ('pedido', 'projeto') then raise exception 'Pedido inválido.'; end if;
  client := left(btrim(coalesce(p->>'client', '')), 80);
  phone := left(regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g'), 13);
  city := left(btrim(coalesce(p->>'city', '')), 80);
  address := left(btrim(coalesce(p->>'address', '')), 240);
  notes := left(btrim(coalesce(p->>'notes', '')), 600);
  deliv := case coalesce(p->>'delivery', '')
    when 'retirada' then 'Retirada'
    when 'entrega' then 'Entrega própria'
    when 'correios' then 'Correios / transportadora'
    else 'A combinar' end;

  if char_length(client) < 2 then raise exception 'Informe seu nome.'; end if;
  if char_length(phone) < 10 then raise exception 'Informe um WhatsApp válido, com DDD.'; end if;

  -- Limite contra abuso: até 3 envios por WhatsApp a cada 10 minutos e 60 por hora no total
  if (select count(*) from public.docs
      where coll = 'orders' and data ? 'siteNo' and data->>'phone' = phone
        and (data->>'createdAt')::bigint > now_ms - 600000) >= 3 then
    raise exception 'Você já enviou vários pedidos agora. Aguarde alguns minutos ou chame no WhatsApp.';
  end if;
  if (select count(*) from public.docs
      where coll = 'orders' and data ? 'siteNo' and (data->>'createdAt')::bigint > now_ms - 3600000) >= 60 then
    raise exception 'Muitos pedidos ao mesmo tempo. Tente de novo em alguns minutos.';
  end if;

  select data into cat from public.docs where id = 'site_public' and coll = 'site';
  if cat is null or cat = '{}'::jsonb then raise exception 'A loja ainda não está no ar.'; end if;
  if coalesce(cat->'store'->>'open', 'true') = 'false' then
    raise exception 'A loja não está recebendo pedidos agora. Chame no WhatsApp.';
  end if;

  if kind = 'pedido' then
    if jsonb_typeof(p->'items') is distinct from 'array' or jsonb_array_length(p->'items') = 0 then
      raise exception 'Seu carrinho está vazio.';
    end if;
    if jsonb_array_length(p->'items') > 30 then raise exception 'Itens demais no mesmo pedido.'; end if;
    for it in select value from jsonb_array_elements(p->'items') loop
      select x into prod from jsonb_array_elements(coalesce(cat->'products', '[]'::jsonb)) as x
        where x->>'id' = it->>'id' limit 1;
      if prod is null then
        raise exception 'Um dos produtos saiu da loja. Atualize a página e confira o carrinho.';
      end if;
      q := greatest(1, least(99, coalesce(nullif(left(regexp_replace(coalesce(it->>'qty', ''), '\D', '', 'g'), 3), '')::int, 1)));
      price := nullif(prod->>'price', '')::numeric;
      promo := nullif(prod->>'promo', '')::numeric;
      unit := case when promo > 0 and (price is null or promo < price) then promo else price end;
      if unit is null or unit <= 0 then raise exception 'O produto % está sem preço. Chame no WhatsApp.', prod->>'name'; end if;
      colors := '{}'::jsonb; cname := '';
      if coalesce(it->>'color', '') <> '' and jsonb_typeof(prod->'colors') = 'array' then
        select c->>'name' into cname from jsonb_array_elements(prod->'colors') as c where c->>'id' = it->>'color' limit 1;
        if cname is null then
          raise exception 'A cor escolhida para % não está mais disponível. Escolha outra.', prod->>'name';
        end if;
        if coalesce(prod->>'base', '') <> '' and prod->>'base' <> it->>'color' then
          colors := jsonb_build_object(prod->>'base', it->>'color');
        end if;
      end if;
      items := items || jsonb_build_array(jsonb_build_object('productId', prod->>'id', 'qty', q, 'unitPrice', unit, 'colors', colors));
      total := total + unit * q;
      lines := lines || q || '× ' || (prod->>'name') || case when cname <> '' then ' (' || cname || ')' else '' end || '; ';
    end loop;
    full_notes := concat_ws(' · ', nullif(notes, ''), case when address <> '' then 'Endereço: ' || address end);
  else
    proj := jsonb_build_object(
      'type', left(btrim(coalesce(p->'project'->>'type', '')), 60),
      'desc', left(btrim(coalesce(p->'project'->>'desc', '')), 1500),
      'size', left(btrim(coalesce(p->'project'->>'size', '')), 60),
      'colors', left(btrim(coalesce(p->'project'->>'colors', '')), 80),
      'qty', left(btrim(coalesce(p->'project'->>'qty', '')), 20),
      'deadline', left(btrim(coalesce(p->'project'->>'deadline', '')), 40),
      'ref', left(btrim(coalesce(p->'project'->>'ref', '')), 300));
    if char_length(proj->>'desc') < 5 then raise exception 'Conte um pouco sobre a peça que você quer.'; end if;
    full_notes := concat_ws(' · ',
      'Projeto: ' || coalesce(nullif(proj->>'type', ''), 'peça personalizada'),
      nullif(proj->>'desc', ''),
      case when proj->>'qty' <> '' then 'Qtd.: ' || (proj->>'qty') end,
      case when proj->>'size' <> '' then 'Tamanho: ' || (proj->>'size') end,
      case when proj->>'colors' <> '' then 'Cores: ' || (proj->>'colors') end,
      case when proj->>'deadline' <> '' then 'Prazo: ' || (proj->>'deadline') end,
      case when proj->>'ref' <> '' then 'Referência: ' || (proj->>'ref') end,
      nullif(notes, ''));
  end if;

  n := nextval('public.site_pedido_seq');
  oid := 'site-' || n;
  brl := 'R$ ' || replace(to_char(total, 'FM9999999990.00'), '.', ',');

  insert into public.docs (id, coll, data, updated_by, updated_at) values (oid, 'orders',
    jsonb_build_object(
      'client', client, 'phone', phone, 'instagram', '', 'city', city, 'origin', 'Site',
      'payment', 'Pix', 'delivery', case when kind = 'projeto' then 'A combinar' else deliv end, 'notes', full_notes,
      'channel', 'site', 'sellerId', '', 'margin', '',
      'date', to_char(now() at time zone 'America/Sao_Paulo', 'YYYY-MM-DD'), 'dueDate', '',
      'deposit', 0, 'shipping', 0, 'items', items, 'status', 'orcamento', 'contact', phone,
      'siteNo', n, 'siteKind', kind, 'siteTotal', total, 'address', address,
      'createdAt', now_ms, 'createdBy', 'site')
    || case when kind = 'projeto' then jsonb_build_object('project', proj) else '{}'::jsonb end,
    null, now());

  msg := case when kind = 'pedido'
    then 'Novo pedido do site #' || n || ' de ' || client || ': ' || rtrim(lines, '; ') || '. Total ' || brl || '. Confira e envie o PIX pelo WhatsApp.'
    else 'Novo projeto pelo site #' || n || ' de ' || client || ': ' || coalesce(nullif(proj->>'type', ''), 'peça personalizada') || '. Responda o orçamento pelo WhatsApp.' end;
  insert into public.docs (id, coll, data, updated_by, updated_at) values ('site-msg-' || n, 'messages',
    jsonb_build_object('authorId', 'site', 'role', '', 'to', 'todos', 'orderId', oid, 'auto', true, 'createdAt', now_ms, 'text', msg),
    null, now());

  return jsonb_build_object('numero', n, 'id', oid, 'total', total, 'kind', kind);
end;
$$;

-- Quem visita o site (sem login) só pode chamar estas duas funções
revoke all on function public.site_catalogo() from public;
revoke all on function public.site_pedido(jsonb) from public;
grant execute on function public.site_catalogo() to anon, authenticated;
grant execute on function public.site_pedido(jsonb) to anon, authenticated;

-- Avisa a API do Supabase que há funções novas
notify pgrst, 'reload schema';
