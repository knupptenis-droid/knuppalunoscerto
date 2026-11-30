-- =====================================================================
-- KNUPP TÊNIS · ÁREA DO ALUNO v10
-- Plano semestral + reajuste anual (IPCA) + situação da mensalidade
-- (automático / em aberto / pago / atrasado) + multa de 2% + bloqueio
-- ATUALIZAÇÃO QUE NÃO APAGA NADA. Precisa das versões anteriores já rodadas.
-- =====================================================================

alter table public.alunos       add column if not exists valor_anterior numeric(10,2);
alter table public.mensalidades add column if not exists situacao_manual text;
do $$ begin
  alter table public.mensalidades drop constraint if exists mensalidades_situacao_manual_check;
  alter table public.mensalidades add constraint mensalidades_situacao_manual_check check (situacao_manual is null or situacao_manual in ('aberto','atrasado'));
end $$;

insert into public.config (chave, valor) values
  ('plano_desconto_sem', '12'),       -- % de desconto do semestral (PIX)
  ('taxa_credito_6x', '8.28'),        -- % da maquininha no crédito em 6x
  ('multa_pct', '2'),                 -- multa por atraso (%)
  ('multa_dias', '7'),                -- multa entra X dias depois do vencimento (10 + 7 = dia 17)
  ('multa_desde', '"2026-12-01"'),    -- só cobra multa de mensalidades que vencem a partir desta data (não pega meses antigos)
  ('reajuste', '{"pct":4.63,"ate_marketing":"2026-12-10","comunicado_de":"2026-12-11","comunicado_ate":"2027-02-01","planos_volta":"2027-01-01","vigencia":"2027-01-01","aplicado_em":null}')
on conflict (chave) do nothing;

-- ---------------------------------------------------------------------
-- Situação da mensalidade
-- ---------------------------------------------------------------------
create or replace function public.mens_atrasada(m public.mensalidades) returns boolean
language sql stable as $$
  select case
    when m.status not in ('pendente','informado') then false
    when m.situacao_manual = 'atrasado' then true
    when m.situacao_manual = 'aberto' then false
    else m.status = 'pendente' and m.vencimento < public.hoje_br() end
$$;

create or replace function public.mens_multa(m public.mensalidades) returns numeric
language sql stable as $$
  select case when public.mens_atrasada(m) and m.status = 'pendente'
               and public.hoje_br() >= m.vencimento + public.cfg_num('multa_dias', 7)::int
               and m.vencimento >= coalesce((select (valor #>> '{}')::date from public.config where chave = 'multa_desde'), m.vencimento)
              then round(m.valor * public.cfg_num('multa_pct', 2) / 100, 2) else 0 end
$$;

-- em dia = nenhuma mensalidade atrasada (respeita o que o professor marcou na mão)
create or replace function public.em_dia(p_aluno bigint) returns boolean
language sql stable as $$
  select not exists (select 1 from public.mensalidades m where m.aluno_id = p_aluno and public.mens_atrasada(m))
$$;

-- ---------------------------------------------------------------------
-- Preços: trimestral (já existia) + semestral
-- ---------------------------------------------------------------------
create or replace function public.plano_precos(p_mensal numeric) returns json
language plpgsql stable as $$
declare d numeric := public.cfg_num('plano_desconto', 10) / 100;
        ds numeric := public.cfg_num('plano_desconto_sem', 12) / 100;
        t1 numeric := public.cfg_num('taxa_credito_1x', 3.15) / 100;
        t3 numeric := public.cfg_num('taxa_credito_3x', 6.12) / 100;
        t6 numeric := public.cfg_num('taxa_credito_6x', 8.28) / 100;
        v_pix numeric; v_c1 numeric; v_p3 numeric; s_pix numeric; s_c1 numeric; s_p6 numeric;
begin
  if coalesce(p_mensal, 0) <= 0 then return null; end if;
  v_pix := ceiling(3 * p_mensal * (1 - d));
  v_c1  := ceiling(v_pix / (1 - t1));
  v_p3  := ceiling(v_pix / (1 - t3) / 3);
  s_pix := ceiling(6 * p_mensal * (1 - ds));
  s_c1  := ceiling(s_pix / (1 - t1));
  s_p6  := ceiling(s_pix / (1 - t6) / 6);
  return json_build_object(
    'mensal', p_mensal, 'cheio', 3 * p_mensal,
    'pix', v_pix, 'cartao1', v_c1, 'parcela3', v_p3, 'cartao3', v_p3 * 3,
    'economia_pix', 3 * p_mensal - v_pix, 'economia_cartao3', 3 * p_mensal - v_p3 * 3,
    'mensal_cartao', ceiling(p_mensal / (1 - t1)),
    'sem', json_build_object('pix', s_pix, 'cartao1', s_c1, 'parcela6', s_p6, 'cartao6', s_p6 * 6, 'cheio', 6 * p_mensal));
end $$;

-- meses do plano: começa no mês atual (se ainda não foi pago) e pula os já pagos/informados
create or replace function public.plano_meses(p_aluno bigint, p_n int) returns date[]
language plpgsql stable as $$
declare v_mes date := date_trunc('month', public.hoje_br())::date; v_out date[] := '{}'; i int := 0;
begin
  while cardinality(v_out) < p_n and i < 36 loop
    if not exists (select 1 from public.mensalidades where aluno_id = p_aluno and competencia = v_mes and status in ('pago','isento','informado')) then
      v_out := v_out || v_mes;
    end if;
    v_mes := (v_mes + interval '1 month')::date; i := i + 1;
  end loop;
  return v_out;
end $$;
create or replace function public.plano_meses(p_aluno bigint) returns date[]
language sql stable as $$ select public.plano_meses(p_aluno, 3) $$;

-- ---------------------------------------------------------------------
-- Pedido de plano: trimestral ou semestral (com camisa de presente)
-- ---------------------------------------------------------------------
create or replace function public.aluno_criar_pedido(p_whatsapp text, p_aluno_id bigint, p_tipo text, p_itens jsonb,
  p_pagamento text default 'pix', p_entrega text default 'retirada', p_endereco text default null, p_observacao text default null) returns json
language plpgsql as $$
declare v_aluno public.alunos%rowtype; v jsonb; v_prod public.produtos%rowtype; v_calc json; v_qtd int;
        v_itens jsonb := '[]'; v_total numeric := 0; v_id bigint; v_preco_aula numeric; v_precos json; v_forma text; v_meses date[];
        v_per text; v_n int; v_nome text; v_camisa jsonb := null; v_parc text;
begin
  select * into v_aluno from public.alunos where id = p_aluno_id and wpp_chave = public.wpp_chave(p_whatsapp) and ativo;
  if not found then return json_build_object('ok', false, 'motivo', 'aluno'); end if;

  if p_tipo = 'aulas' then
    if not public.em_dia(v_aluno.id) then return json_build_object('ok', false, 'motivo', 'mensalidade'); end if;
    v_qtd := greatest(1, least(20, coalesce((p_itens -> 0 ->> 'qtd')::int, 1)));
    v_preco_aula := public.cfg_num('preco_aula', 70);
    v_itens := jsonb_build_array(jsonb_build_object('nome', 'Aula avulsa (crédito)', 'qtd', v_qtd, 'preco', v_preco_aula));
    v_total := v_qtd * v_preco_aula;
  elsif p_tipo = 'plano' then
    if not public.em_dia(v_aluno.id) then return json_build_object('ok', false, 'motivo', 'mensalidade'); end if;
    if coalesce((p_itens -> 0 ->> 'aceite')::boolean, false) is not true then return json_build_object('ok', false, 'motivo', 'aceite'); end if;
    v_precos := public.plano_precos(v_aluno.valor_mensal);
    if v_precos is null then return json_build_object('ok', false, 'motivo', 'sem_valor'); end if;
    if exists (select 1 from public.pedidos where aluno_id = v_aluno.id and tipo = 'plano' and status in ('aguardando','informado')) then
      return json_build_object('ok', false, 'motivo', 'plano_pendente');
    end if;
    v_per := case when p_itens -> 0 ->> 'periodo' = 'semestral' then 'semestral' else 'trimestral' end;
    v_n := case v_per when 'semestral' then 6 else 3 end;
    v_nome := case v_per when 'semestral' then 'Plano semestral' else 'Plano trimestral' end;
    v_forma := coalesce(p_itens -> 0 ->> 'forma', 'pix');
    if v_per = 'trimestral' then
      if v_forma not in ('pix','cartao1','cartao3') then v_forma := 'pix'; end if;
      v_total := (v_precos ->> case v_forma when 'pix' then 'pix' when 'cartao1' then 'cartao1' else 'cartao3' end)::numeric;
      v_parc := '3x de R$ ' || (v_precos ->> 'parcela3') || ' sem juros';
    else
      if v_forma not in ('pix','cartao1','cartao6') then v_forma := 'pix'; end if;
      v_total := (v_precos -> 'sem' ->> case v_forma when 'pix' then 'pix' when 'cartao1' then 'cartao1' else 'cartao6' end)::numeric;
      v_parc := '6x de R$ ' || (v_precos -> 'sem' ->> 'parcela6') || ' sem juros';
      -- camisa de presente (opcional: só se a escola tiver a camisa cadastrada)
      if p_itens -> 0 -> 'camisa' ->> 'produto_id' is not null then
        select * into v_prod from public.produtos where id = p_itens -> 0 -> 'camisa' ->> 'produto_id';
        if found then
          v_calc := public.loja_preco_item(v_prod, coalesce(p_itens -> 0 -> 'camisa' -> 'escolhas', '{}'));
          if not (v_calc ->> 'ok')::boolean then return json_build_object('ok', false, 'motivo', 'camisa'); end if;
          v_camisa := jsonb_build_object('produto_id', v_prod.id, 'nome', v_prod.nome, 'opcoes', v_calc ->> 'descricao');
        end if;
      end if;
    end if;
    v_meses := public.plano_meses(v_aluno.id, v_n);
    v_itens := jsonb_build_array(jsonb_build_object('nome', v_nome, 'periodo', v_per, 'qtd', 1, 'preco', v_total, 'forma', v_forma,
      'parcelas', case v_forma when 'cartao3' then 3 when 'cartao6' then 6 else 1 end, 'meses', to_jsonb(v_meses),
      'camisa', v_camisa, 'aceite_em', now(),
      'opcoes', case v_forma when 'pix' then 'PIX à vista' when 'cartao1' then 'Cartão à vista' else v_parc end
                || case when v_camisa is not null then ' · camisa ' || (v_camisa ->> 'opcoes') else '' end));
    p_pagamento := case when v_forma = 'pix' then 'pix' else 'cartao' end;
    p_entrega := 'retirada';
  elsif p_tipo = 'loja' then
    if jsonb_array_length(coalesce(p_itens, '[]')) = 0 then return json_build_object('ok', false, 'motivo', 'vazio'); end if;
    for v in select * from jsonb_array_elements(p_itens) loop
      select * into v_prod from public.produtos where id = v ->> 'produto_id' and ativo;
      if not found then return json_build_object('ok', false, 'motivo', 'produto'); end if;
      v_calc := public.loja_preco_item(v_prod, coalesce(v -> 'escolhas', '{}'));
      if not (v_calc ->> 'ok')::boolean then return (v_calc::jsonb || jsonb_build_object('produto', v_prod.nome))::json; end if;
      v_qtd := greatest(1, least(50, coalesce((v ->> 'qtd')::int, 1)));
      v_itens := v_itens || jsonb_build_object('produto_id', v_prod.id, 'nome', v_prod.nome, 'opcoes', v_calc ->> 'descricao',
                   'qtd', v_qtd, 'preco', (v_calc ->> 'preco')::numeric);
      v_total := v_total + v_qtd * (v_calc ->> 'preco')::numeric;
    end loop;
  else
    return json_build_object('ok', false, 'motivo', 'tipo');
  end if;

  insert into public.pedidos (aluno_id, tipo, itens, total, pagamento, entrega, endereco, observacao)
  values (v_aluno.id, p_tipo, v_itens, v_total, case when p_pagamento = 'cartao' then 'cartao' else 'pix' end,
          case when p_entrega = 'entrega' then 'entrega' else 'retirada' end, nullif(btrim(p_endereco), ''), nullif(btrim(p_observacao), ''))
  returning id into v_id;
  return json_build_object('ok', true, 'pedido_id', v_id, 'total', v_total);
end $$;

-- "Recebi": plano marca os meses como pagos; semestral gera o pedido da camisa (já baixa o estoque)
create or replace function public.admin_pedido_status(p_id bigint, p_status text, p_forma text default null) returns json
language plpgsql as $$
declare v_p public.pedidos%rowtype; v_qtd int; i int; v_mes date; v_meses jsonb; v_parte numeric; v_dia int; v_rec int; v_forma text;
        v_nome text; v_cam jsonb; v_novo bigint;
begin
  select * into v_p from public.pedidos where id = p_id for update;
  if not found then return json_build_object('ok', false); end if;
  update public.pedidos set status = p_status, atualizado_em = now(),
    forma = case when p_status in ('pago','separado','entregue') then coalesce(nullif(p_forma, ''), forma, case when pagamento = 'cartao' then 'Cartão' else 'PIX' end) else forma end,
    pago_em = case when p_status in ('pago','separado','entregue') then coalesce(pago_em, now()) else pago_em end,
    recibo = case when p_status in ('pago','separado','entregue') then coalesce(recibo, nextval('public.recibo_seq')::int) else recibo end
   where id = p_id returning recibo, forma into v_rec, v_forma;

  if p_status in ('pago','separado','entregue') and not v_p.creditado and v_p.aluno_id is not null then
    if v_p.tipo = 'aulas' then
      v_qtd := coalesce((v_p.itens -> 0 ->> 'qtd')::int, 1);
      for i in 1..v_qtd loop
        insert into public.creditos (aluno_id, origem, tipo, motivo, expira_em)
        values (v_p.aluno_id, 'compra', 'aula', 'Compra #' || v_p.id, '2099-12-31');
      end loop;
    elsif v_p.tipo = 'plano' then
      v_nome := coalesce(v_p.itens -> 0 ->> 'nome', 'Plano trimestral');
      v_meses := v_p.itens -> 0 -> 'meses';
      v_parte := round(v_p.total / greatest(jsonb_array_length(v_meses), 1), 2);
      select dia_vencimento into v_dia from public.alunos where id = v_p.aluno_id;
      for v_mes in select (x #>> '{}')::date from jsonb_array_elements(v_meses) x loop
        insert into public.mensalidades (aluno_id, competencia, valor, vencimento, status, forma, pago_em, recibo, plano, observacao)
        values (v_p.aluno_id, v_mes, v_parte, v_mes + (least(greatest(coalesce(v_dia, 10), 1), 28) - 1), 'pago',
                v_nome || ' · ' || v_forma, now(), v_rec, v_p.id, v_nome || ' #' || v_p.id)
        on conflict (aluno_id, competencia) do update set status = 'pago', valor = excluded.valor, forma = excluded.forma,
          pago_em = excluded.pago_em, recibo = excluded.recibo, plano = excluded.plano, observacao = excluded.observacao, situacao_manual = null;
      end loop;
      v_cam := v_p.itens -> 0 -> 'camisa';
      if v_cam is not null and jsonb_typeof(v_cam) = 'object' then
        insert into public.pedidos (aluno_id, tipo, itens, total, pagamento, entrega, observacao)
        values (v_p.aluno_id, 'loja', jsonb_build_array(jsonb_build_object('produto_id', v_cam ->> 'produto_id', 'nome', v_cam ->> 'nome',
                  'opcoes', v_cam ->> 'opcoes', 'qtd', 1, 'preco', 0)), 0, 'pix', 'retirada', 'Presente do plano semestral #' || v_p.id)
        returning id into v_novo;
        update public.pedidos set status = 'pago', pago_em = now(), forma = 'Presente', creditado = true where id = v_novo;  -- baixa o estoque
      end if;
    end if;
    update public.pedidos set creditado = true where id = p_id;
  end if;
  return json_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- Área do aluno v10
-- ---------------------------------------------------------------------
create or replace function public.aluno_area_v10(p_whatsapp text) returns json
language plpgsql as $$
declare v_base jsonb; v_pct numeric;
begin
  v_base := public.aluno_area_v8(p_whatsapp)::jsonb;
  if not (v_base ->> 'ok')::boolean then return v_base::json; end if;
  v_pct := coalesce((select (valor ->> 'pct')::numeric from public.config where chave = 'reajuste'), 0);
  return (v_base || jsonb_build_object(
    'plano', (select coalesce(jsonb_object_agg(a.id, jsonb_build_object(
        'precos', public.plano_precos(a.valor_mensal),
        'ativo_ate', public.plano_ativo_ate(a.id),
        'meses', to_jsonb(public.plano_meses(a.id, 3)),
        'meses6', to_jsonb(public.plano_meses(a.id, 6)),
        'pendente', exists (select 1 from public.pedidos p where p.aluno_id = a.id and p.tipo = 'plano' and p.status in ('aguardando','informado')),
        'pedido_pendente', (select p.id from public.pedidos p where p.aluno_id = a.id and p.tipo = 'plano' and p.status in ('aguardando','informado') order by p.id desc limit 1),
        'ativo_nome', (select split_part(m.observacao, ' #', 1) from public.mensalidades m where m.aluno_id = a.id and m.plano is not null and m.status = 'pago'
                         order by m.competencia desc limit 1))), '{}')
      from public.alunos a where a.wpp_chave = public.wpp_chave(p_whatsapp) and a.ativo),
    'cobranca', (select coalesce(jsonb_object_agg(a.id, jsonb_build_object(
        'em_dia', public.em_dia(a.id),
        'valor_mensal', a.valor_mensal,
        'valor_anterior', a.valor_anterior,
        'valor_reajustado', case when coalesce(a.valor_mensal, 0) > 0 then ceiling(a.valor_mensal * (1 + v_pct / 100)) end,
        'mens', (select coalesce(jsonb_object_agg(m.id, jsonb_build_object('sm', m.situacao_manual, 'atrasada', public.mens_atrasada(m),
                   'multa', public.mens_multa(m), 'competencia', m.competencia)), '{}')
                   from public.mensalidades m where m.aluno_id = a.id and m.competencia >= public.hoje_br() - 400))), '{}')
      from public.alunos a where a.wpp_chave = public.wpp_chave(p_whatsapp) and a.ativo),
    'hoje', public.hoje_br()
  ))::json;
end $$;

-- ---------------------------------------------------------------------
-- Painel: financeiro com situação manual e multa
-- ---------------------------------------------------------------------
create or replace function public.admin_financeiro(p_mes date) returns json
language plpgsql as $$
declare v_mes date := date_trunc('month', p_mes)::date;
begin
  if v_mes <= date_trunc('month', public.hoje_br() + 40)::date then perform public.gerar_mensalidades(v_mes); end if;
  return json_build_object(
    'mes', v_mes, 'hoje', public.hoje_br(),
    'itens', (select coalesce(json_agg(json_build_object('id', m.id, 'aluno_id', m.aluno_id, 'nome', a.nome, 'whatsapp', a.whatsapp,
        'responsavel', a.responsavel, 'valor', m.valor, 'vencimento', m.vencimento, 'status', m.status, 'forma', m.forma,
        'pago_em', m.pago_em, 'recibo', m.recibo, 'observacao', m.observacao, 'plano', m.plano,
        'situacao_manual', m.situacao_manual, 'atrasada', public.mens_atrasada(m), 'multa', public.mens_multa(m)) order by a.nome), '[]')
        from public.mensalidades m join public.alunos a on a.id = m.aluno_id where m.competencia = v_mes),
    'atrasadas_outros_meses', (select coalesce(json_agg(json_build_object('id', m.id, 'aluno_id', m.aluno_id, 'nome', a.nome, 'whatsapp', a.whatsapp,
        'responsavel', a.responsavel, 'valor', m.valor, 'vencimento', m.vencimento, 'competencia', m.competencia, 'status', m.status,
        'situacao_manual', m.situacao_manual, 'atrasada', public.mens_atrasada(m), 'multa', public.mens_multa(m))), '[]')
        from public.mensalidades m join public.alunos a on a.id = m.aluno_id
        where m.competencia < v_mes and m.status in ('pendente','informado')),
    'historico', (select coalesce(json_agg(x order by x.mes), '[]') from (
        select to_char(competencia, 'YYYY-MM') as mes, sum(valor) filter (where status = 'pago') as recebido, sum(valor) as previsto
          from public.mensalidades where competencia >= v_mes - interval '5 months' and competencia <= v_mes group by 1) x)
  );
end $$;

-- marcar na mão: auto | aberto | atrasado  (pago = botão "Recebi")
create or replace function public.admin_mensalidade_situacao(p_id bigint, p_situacao text) returns json
language plpgsql as $$
begin
  if p_situacao = 'pago' then
    update public.mensalidades set status = 'pago', situacao_manual = null, forma = coalesce(forma, 'PIX'), pago_em = coalesce(pago_em, now()),
           recibo = coalesce(recibo, nextval('public.recibo_seq')::int) where id = p_id;
  else
    update public.mensalidades set situacao_manual = case when p_situacao in ('aberto','atrasado') then p_situacao end,
           status = case when status in ('pago','isento') then 'pendente' else status end,
           forma = case when status in ('pago','isento') then null else forma end,
           pago_em = case when status in ('pago','isento') then null else pago_em end
     where id = p_id;
  end if;
  return json_build_object('ok', found);
end $$;

-- reajuste anual: aplica o novo valor de cada aluno (lista conferida pelo professor)
create or replace function public.admin_aplicar_reajuste(p_itens jsonb, p_desde date) returns json
language plpgsql as $$
declare it jsonb; n int := 0; v_val numeric;
begin
  for it in select * from jsonb_array_elements(coalesce(p_itens, '[]')) loop
    v_val := (it ->> 'valor')::numeric;
    continue when v_val is null or v_val <= 0;
    update public.alunos set valor_anterior = valor_mensal, valor_mensal = v_val
     where id = (it ->> 'id')::bigint and coalesce(valor_mensal, 0) > 0 and valor_mensal <> v_val;
    if found then
      n := n + 1;
      update public.mensalidades set valor = v_val
       where aluno_id = (it ->> 'id')::bigint and competencia >= date_trunc('month', p_desde)::date and status = 'pendente' and plano is null;
    end if;
  end loop;
  update public.config set valor = jsonb_set(valor, '{aplicado_em}', to_jsonb(public.hoje_br()::text)) where chave = 'reajuste';
  return json_build_object('ok', true, 'alterados', n);
end $$;

notify pgrst, 'reload schema';
