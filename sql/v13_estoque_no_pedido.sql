-- V13: coluna ESTOQUE no pedido (Central de Pedidos BDC)
-- Só acrescenta coisas: nada é apagado dos pedidos existentes.

alter table public.listas add column if not exists pede_estoque boolean not null default false;
update public.listas l set pede_estoque = true from public.setores s where s.id = l.setor_id and s.nome ilike 'padaria%';

create table if not exists public.estoques_pedido (
  pedido_id uuid not null references public.pedidos(id) on delete cascade,
  produto_id uuid not null references public.produtos(id) on delete cascade,
  estoque numeric not null check (estoque >= 0 and estoque <= 99999),
  atualizado_em timestamptz not null default now(),
  primary key (pedido_id, produto_id)
);
create index if not exists estoques_pedido_produto_idx on public.estoques_pedido(produto_id);
alter table public.estoques_pedido enable row level security;
revoke all on public.estoques_pedido from anon;
revoke all on public.estoques_pedido from authenticated;
grant select on public.estoques_pedido to authenticated;

drop policy if exists estoques_select on public.estoques_pedido;
create policy estoques_select on public.estoques_pedido for select to authenticated using (
  exists (select 1 from public.pedidos p where p.id = estoques_pedido.pedido_id and (
    p.usuario_id = (select auth.uid())
    or exists (select 1 from public.usuarios u where u.id = (select auth.uid()) and u.ativo = true
               and u.status::text = 'APROVADO' and u.perfil::text in ('ADMIN','COMPRADOR','DEV')))));
drop policy if exists manutencao_somente_ativos on public.estoques_pedido;
create policy manutencao_somente_ativos on public.estoques_pedido as restrictive for all to authenticated
  using (exists (select 1 from public.usuarios u where u.id = (select auth.uid()) and u.ativo = true))
  with check (exists (select 1 from public.usuarios u where u.id = (select auth.uid()) and u.ativo = true));

create or replace function public.bdc_salvar_estoque_rascunho(p_pedido_id uuid, p_produto_id uuid, p_estoque numeric)
returns void language plpgsql security definer set search_path = '' as $$
declare v_tipo text;
begin
  if not exists (select 1 from public.usuarios u where u.id = (select auth.uid()) and u.ativo = true and u.status::text = 'APROVADO') then
    raise exception 'Usuário não autorizado.';
  end if;
  select p.tipo into v_tipo from public.pedidos p
   where p.id = p_pedido_id and p.usuario_id = (select auth.uid()) and p.status_operacional = 'EM_PREENCHIMENTO';
  if v_tipo is null then raise exception 'Pedido em andamento não encontrado ou sem permissão.'; end if;
  if not exists (select 1 from public.produtos pr where pr.id = p_produto_id and pr.tipo = v_tipo) then
    raise exception 'Produto não pertence a esta lista.';
  end if;
  if p_estoque is null then
    delete from public.estoques_pedido where pedido_id = p_pedido_id and produto_id = p_produto_id;
  else
    if p_estoque < 0 or p_estoque > 99999 then raise exception 'Estoque inválido.'; end if;
    insert into public.estoques_pedido (pedido_id, produto_id, estoque) values (p_pedido_id, p_produto_id, p_estoque)
    on conflict (pedido_id, produto_id) do update set estoque = excluded.estoque, atualizado_em = now();
  end if;
  update public.pedidos set ultima_atividade_em = now() where id = p_pedido_id;
end $$;
revoke all on function public.bdc_salvar_estoque_rascunho(uuid,uuid,numeric) from public, anon;
grant execute on function public.bdc_salvar_estoque_rascunho(uuid,uuid,numeric) to authenticated;

drop function if exists public.bdc_enviar_pedido(uuid, jsonb, date, text);
create or replace function public.bdc_enviar_pedido(p_pedido_id uuid, p_itens jsonb, p_previsao date default null, p_observacao text default null, p_estoques jsonb default null)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_ped public.pedidos%rowtype; v_user public.usuarios%rowtype; v_lista public.listas%rowtype;
  v_item jsonb; v_prod public.produtos%rowtype; v_qtd numeric; v_dia text; v_n int := 0; v_correcao boolean := false;
  v_est numeric; v_falta text;
begin
  select * into v_user from public.usuarios u
   where u.id = (select auth.uid()) and u.ativo = true and u.status::text = 'APROVADO';
  if v_user.id is null then raise exception 'Usuário não autorizado.'; end if;

  select * into v_ped from public.pedidos where id = p_pedido_id for update;
  if v_ped.id is null then raise exception 'Pedido não encontrado.'; end if;
  if v_ped.usuario_id <> v_user.id then raise exception 'Este pedido é de outro colaborador.'; end if;

  select * into v_lista from public.listas where codigo = v_ped.tipo;
  if v_lista.codigo is null then raise exception 'Lista de pedido não encontrada.'; end if;
  if v_user.perfil::text in ('OPERADOR','COMPRADOR') and v_user.setor_id is not null and v_user.setor_id <> v_lista.setor_id then
    raise exception 'Esta lista é de outro setor.';
  end if;

  if v_ped.status_operacional = 'CONFERIDO' then
    raise exception 'O comprador já conferiu este pedido. Para mudar alguma coisa, fale com ele.';
  elsif v_ped.status_operacional = 'FINALIZADO' then
    if v_ped.data <> public.bdc_hoje() then
      raise exception 'Este pedido é de outro dia e não pode mais ser corrigido.';
    end if;
    if exists (select 1 from public.alteracoes_pedido a
               where a.pedido_id = p_pedido_id and a.acao in ('ALTEROU','INCLUIU','EXCLUIU')) then
      raise exception 'O comprador já ajustou este pedido. Para mudar alguma coisa, fale com ele.';
    end if;
    v_correcao := true;
  elsif v_ped.status_operacional <> 'EM_PREENCHIMENTO' then
    raise exception 'Situação do pedido não permite envio: %', v_ped.status_operacional;
  end if;

  if jsonb_typeof(p_itens) is distinct from 'array' then raise exception 'Lista de itens inválida.'; end if;

  if v_lista.exige_previsao then
    if p_previsao is null then raise exception 'Informe a data prevista de chegada.'; end if;
    if p_previsao < v_ped.data then raise exception 'A chegada não pode ser anterior à data do pedido.'; end if;
    if extract(isodow from p_previsao) in (6,7) then raise exception 'Escolha um dia útil, de segunda a sexta.'; end if;
  end if;

  -- estoque: obrigatório para todos os produtos ativos quando a lista pede
  if v_lista.pede_estoque then
    if jsonb_typeof(p_estoques) is distinct from 'array' then
      raise exception 'Informe o estoque de todos os produtos (0 se não tiver).';
    end if;
    delete from public.estoques_pedido where pedido_id = p_pedido_id;
    for v_item in select * from jsonb_array_elements(p_estoques) loop
      if coalesce(v_item->>'estoque','') = '' then continue; end if;
      v_est := (v_item->>'estoque')::numeric;
      if v_est < 0 or v_est > 99999 then raise exception 'Estoque inválido.'; end if;
      select * into v_prod from public.produtos pr where pr.id = (v_item->>'produto_id')::uuid;
      if v_prod.id is null or v_prod.tipo <> v_ped.tipo then continue; end if;
      insert into public.estoques_pedido (pedido_id, produto_id, estoque) values (p_pedido_id, v_prod.id, v_est)
      on conflict (pedido_id, produto_id) do update set estoque = excluded.estoque, atualizado_em = now();
    end loop;
    select pr.descricao into v_falta from public.produtos pr
     where pr.tipo = v_ped.tipo and pr.ativo
       and not exists (select 1 from public.estoques_pedido e where e.pedido_id = p_pedido_id and e.produto_id = pr.id)
     order by pr.descricao limit 1;
    if v_falta is not null then raise exception '%: informe o estoque (0 se não tiver).', v_falta; end if;
  end if;

  delete from public.itens_pedido where pedido_id = p_pedido_id;

  for v_item in select * from jsonb_array_elements(p_itens) loop
    v_qtd := (v_item->>'quantidade')::numeric;
    if v_qtd is null or v_qtd <= 0 then continue; end if;
    select * into v_prod from public.produtos pr where pr.id = (v_item->>'produto_id')::uuid;
    if v_prod.id is null then raise exception 'Produto não encontrado.'; end if;
    if v_prod.tipo <> v_ped.tipo then raise exception 'O produto % não pertence a esta lista.', v_prod.descricao; end if;
    if upper(v_prod.gramatura) in ('UNIDADE','UND','UN') and v_qtd <> trunc(v_qtd) then
      raise exception '% é vendido por unidade: use número inteiro.', v_prod.descricao;
    end if;
    v_dia := nullif(upper(trim(coalesce(v_item->>'dia',''))),'');
    if coalesce(array_length(v_prod.dias_entrega,1),0) > 0 then
      if v_dia is null then raise exception '%: escolha o dia de entrega.', v_prod.descricao; end if;
      if not (v_dia = any(v_prod.dias_entrega)) then raise exception '%: dia de entrega não permitido.', v_prod.descricao; end if;
    else
      v_dia := null;
    end if;
    insert into public.itens_pedido (pedido_id, produto_id, codigo, descricao, gramatura, quantidade, quantidade_original, dia_entrega)
    values (p_pedido_id, v_prod.id, v_prod.codigo, v_prod.descricao, v_prod.gramatura, v_qtd, v_qtd, v_dia);
    v_n := v_n + 1;
  end loop;

  if v_n = 0 then raise exception 'Informe a quantidade de pelo menos um produto.'; end if;

  update public.pedidos set
    status = 'FINALIZADO',
    status_operacional = 'FINALIZADO',
    setor_id = v_lista.setor_id,
    previsao_chegada = case when v_lista.exige_previsao then p_previsao else previsao_chegada end,
    observacao = coalesce(nullif(trim(p_observacao),''), observacao),
    ultima_atividade_em = now(),
    finalizado_em = case when v_correcao then finalizado_em else now() end
  where id = p_pedido_id;

  if v_correcao then
    insert into public.alteracoes_pedido (pedido_id, acao, observacao, alterado_por, perfil_responsavel)
    values (p_pedido_id, 'LOJA_CORRIGIU', 'Loja corrigiu o pedido no mesmo dia (' || v_n || ' itens)', v_user.id, v_user.perfil::text);
  end if;

  return jsonb_build_object('pedido_id', p_pedido_id, 'itens', v_n, 'correcao', v_correcao,
                            'finalizado_em', (select finalizado_em from public.pedidos where id = p_pedido_id));
end;
$function$;
revoke all on function public.bdc_enviar_pedido(uuid,jsonb,date,text,jsonb) from public, anon;
grant execute on function public.bdc_enviar_pedido(uuid,jsonb,date,text,jsonb) to authenticated;
