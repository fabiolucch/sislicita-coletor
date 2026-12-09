-- 046: marcar exemplo (👍/👎) sem esbarrar na triagem do perfil (dez/2026)
--
-- Problema: triar_perfil chamava compor_perfil logo no início, e compor_perfil grava emb/calib em perfis_busca.
-- Essa gravação trava a linha do perfil até o fim da transação; a triagem inteira (calibragem + varredura de
-- todos os editais abertos com vetor) leva de 30 s a 90 s no banco atual. Enquanto isso, o PATCH que grava
-- exemplos_pos/exemplos_neg (botões 👍/👎) ficava esperando a trava e caía no statement_timeout de 8 s do papel
-- authenticated: "canceling statement due to statement timeout" (57014). O mesmo acontecia com triar_pca
-- ("lock timeout" ao gravar funil_pca).
--
-- Correção:
-- 1) _perfil_composto calcula vetor e calibragem SEM gravar; compor_perfil continua existindo (só grava o resultado).
-- 2) triar_perfil grava emb, calib, funil e triado_em numa única atualização no fim: a linha do perfil fica travada
--    só por milissegundos.
-- 3) marcar_exemplo grava o exemplo de forma atômica (sem ler-e-regravar a lista inteira, que perdia cliques
--    rápidos em sequência).

create or replace function public._perfil_composto(p_id uuid, out emb halfvec(768), out calib jsonb)
language plpgsql stable security definer set search_path = public, extensions set statement_timeout = '120s' as $$
declare p perfis_busca; d real[]; po real[]; ne real[]; v real[]; ve halfvec(768); med real; alto real; pos_sim real; n int := 768;
begin
  select * into p from perfis_busca where id = p_id;
  d := case when p.emb_desc is null then null else p.emb_desc::vector::real[] end;
  select avg(e.emb::vector)::real[] into po from edital_emb e where e.oportunidade_id = any(p.exemplos_pos);
  select avg(e.emb::vector)::real[] into ne from edital_emb e where e.oportunidade_id = any(p.exemplos_neg);
  if d is null and po is null then emb := null; calib := null; return; end if;
  select array_agg(coalesce(d[i], 0) + coalesce(po[i], 0) - 0.5 * coalesce(ne[i], 0) order by i) into v from generate_series(1, n) i;
  ve := l2_normalize(v::vector)::halfvec(768);
  -- calibragem: mediana dos editais abertos = nota 0; nivel dos exemplos bons (ou o 0,3% mais parecido) = nota 85
  select percentile_cont(0.5) within group (order by s), percentile_cont(0.997) within group (order by s) into med, alto
  from (select 1 - (e.emb <=> ve) as s from edital_emb e join oportunidades o on o.id = e.oportunidade_id where o.data_fim_proposta > now()) x;
  select avg(1 - (e.emb <=> ve)) into pos_sim from edital_emb e where e.oportunidade_id = any(p.exemplos_pos);
  if pos_sim is not null and alto is not null then alto := least(alto, pos_sim); end if;
  if med is null then med := 0.5; alto := 0.8; end if;
  alto := greatest(alto, med + 0.04);
  emb := ve;
  calib := jsonb_build_object('med', med, 'alto', alto, 'pos', pos_sim);
end $$;
revoke execute on function public._perfil_composto(uuid) from public, anon, authenticated;

create or replace function public.compor_perfil(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions set statement_timeout = '120s' as $$
declare c record;
begin
  if not public._perfil_ok(p_id) then raise exception 'sem permissao neste perfil'; end if;
  select * into c from public._perfil_composto(p_id);
  update perfis_busca set emb = c.emb, calib = c.calib where id = p_id;
  if c.emb is null then return jsonb_build_object('erro', 'descreva o perfil ou marque exemplos'); end if;
  return c.calib;
end $$;

create or replace function public.triar_perfil(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions set statement_timeout = '180s' as $$
declare p perfis_busca; cp record; q tsquery; x tsquery; med real; alto real; f jsonb;
begin
  if not public._perfil_ok(p_id) then raise exception 'sem permissao neste perfil'; end if;
  if not pg_try_advisory_xact_lock(hashtext('triar:' || p_id::text)) then
    return jsonb_build_object('erro', 'Já existe uma triagem deste perfil em andamento. Aguarde 1 ou 2 minutos e recarregue a página.');
  end if;
  -- calcula sem gravar: a linha do perfil só é travada na atualização final
  select * into cp from public._perfil_composto(p_id);
  select * into p from perfis_busca where id = p_id;
  if cp.emb is null then
    update perfis_busca set emb = null, calib = null where id = p_id;
    return jsonb_build_object('erro', 'descreva o perfil ou marque exemplos');
  end if;
  p.emb := cp.emb; p.calib := cp.calib;
  med := (p.calib->>'med')::real; alto := (p.calib->>'alto')::real;
  q := case when cardinality(p.palavras_incluir) > 0 then websearch_to_tsquery('portuguese', (select string_agg('"' || w || '"', ' OR ') from unnest(p.palavras_incluir) w)) end;
  x := case when cardinality(p.palavras_excluir) > 0 then websearch_to_tsquery('portuguese', (select string_agg('"' || w || '"', ' OR ') from unnest(p.palavras_excluir) w)) end;

  create temp table _tri on commit drop as
  select o.id as oportunidade_id, s.s, s.ns, k.kp, k.kn,
    greatest(0, least(100, s.ns + k.kp - k.kn)) as nota,
    case
      when o.situacao is distinct from 'Divulgada no PNCP' then 'Situação: ' || coalesce(o.situacao, '?')
      when cardinality(p.ufs) > 0 and not (o.uf = any(p.ufs)) then 'UF fora do perfil (' || coalesce(o.uf, '?') || ')'
      when cardinality(p.modalidades) > 0 and not (o.modalidade = any(p.modalidades)) then 'Modalidade fora do perfil'
      when p.valor_min is not null and not o.valor_sigiloso and coalesce(o.valor_estimado, 0) > 0 and o.valor_estimado < p.valor_min then 'Valor abaixo do mínimo'
      when p.valor_max is not null and not o.valor_sigiloso and o.valor_estimado > p.valor_max then 'Valor acima do máximo'
      when o.data_fim_proposta < now() + make_interval(days => p.dias_min_abertura) then 'Prazo curto (menos de ' || p.dias_min_abertura || ' dias)'
    end as regra
  from oportunidades o
  join edital_emb e on e.oportunidade_id = o.id
  cross join lateral (select 1 - (e.emb <=> p.emb) as s0) s0
  cross join lateral (select s0.s0 as s, round(greatest(0, (s0.s0 - med) / nullif(alto - med, 0)) * 85)::int as ns) s
  cross join lateral (select case when q is not null and o.objeto_tsv @@ q then 10 else 0 end as kp,
                             case when x is not null and o.objeto_tsv @@ x then 20 else 0 end as kn) k
  where o.data_fim_proposta > now();

  alter table _tri add column faixa text;
  update _tri set faixa = case when regra is not null then 'regra' when nota >= p.nota_alta then 'alta' when nota >= p.nota_revisao then 'revisao' else 'baixa' end where true;

  delete from triagem where perfil_id = p_id;
  insert into triagem (perfil_id, oportunidade_id, nota, faixa, sem, motivo, comp)
  select p_id, t.oportunidade_id, t.nota, t.faixa, t.s,
    coalesce(t.regra, case when t.nota >= p.nota_alta then 'Muito parecido com o perfil' when t.nota >= p.nota_revisao then 'Parecido; confira' else 'Pouco parecido com o perfil' end),
    jsonb_build_object('sem', t.ns, 'reforco', t.kp, 'penal', t.kn)
  from _tri t
  where t.faixa in ('alta', 'revisao')
     or (t.faixa = 'baixa' and t.nota >= p.nota_revisao - 10)
     or (t.faixa = 'regra' and t.nota >= p.nota_revisao)
     or t.oportunidade_id = any(coalesce(p.exemplos_pos, '{}') || coalesce(p.exemplos_neg, '{}'));

  select jsonb_build_object(
    'abertos', (select count(*) from oportunidades where data_fim_proposta > now()),
    'com_vetor', count(*),
    'alta', count(*) filter (where faixa = 'alta'),
    'revisao', count(*) filter (where faixa = 'revisao'),
    'baixa', count(*) filter (where faixa = 'baixa'),
    'regra', count(*) filter (where faixa = 'regra'),
    'cortes', (select coalesce(jsonb_object_agg(m, c), '{}'::jsonb) from (
        select regexp_replace(regra, ' \(.*$', '') m, count(*) c from _tri where faixa = 'regra' group by 1) z),
    'quase', count(*) filter (where faixa = 'baixa' and nota >= p.nota_revisao - 10),
    'regra_bons', count(*) filter (where faixa = 'regra' and nota >= p.nota_alta),
    'calib', p.calib, 'em', now())
  into f from _tri;
  -- única gravação no perfil, no fim
  update perfis_busca set emb = p.emb, calib = p.calib, funil = f, triado_em = now() where id = p_id;
  insert into funil_diario (perfil_id, dia, dados) values (p_id, current_date, f)
  on conflict (perfil_id, dia) do update set dados = excluded.dados;
  return f;
end $$;

-- grava 👍/👎/remover numa única instrução, com as permissões do próprio usuário (RLS)
create or replace function public.marcar_exemplo(p_id uuid, p_op bigint, p_tipo text) returns boolean
language plpgsql security invoker set search_path = public set lock_timeout = '5s' as $$
begin
  if p_tipo not in ('pos', 'neg', 'remover') then raise exception 'tipo de exemplo inválido'; end if;
  update perfis_busca set
    exemplos_pos = case when p_tipo = 'pos' then array_append(array_remove(coalesce(exemplos_pos, '{}'), p_op), p_op) else array_remove(coalesce(exemplos_pos, '{}'), p_op) end,
    exemplos_neg = case when p_tipo = 'neg' then array_append(array_remove(coalesce(exemplos_neg, '{}'), p_op), p_op) else array_remove(coalesce(exemplos_neg, '{}'), p_op) end
  where id = p_id;
  if not found then raise exception 'perfil não encontrado ou sem permissão'; end if;
  return true;
end $$;
revoke execute on function public.marcar_exemplo(uuid, bigint, text) from public, anon;
grant execute on function public.marcar_exemplo(uuid, bigint, text) to authenticated, service_role;
