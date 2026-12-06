-- 045: economia de tokens do Gemini (dez/2026)
-- 1) o PCA deixa de apagar e regravar os itens a cada atualizacao do plano: os ids ficam estaveis,
--    entao vetor, triagem, radar e avaliacao por IA nao se perdem (antes eram refeitos e pagos de novo).
--    Se a descricao (ou a classificacao) mudar, o vetor e a avaliacao por IA antigos deixam de valer.
-- 2) vetores reaproveitados por texto identico (hash md5 do texto enviado ao Gemini).
-- 3) o site registra o proprio uso do Gemini em ia_uso.

alter table public.pca_emb    add column if not exists h uuid;
alter table public.edital_emb add column if not exists h uuid;
create index if not exists pca_emb_h    on public.pca_emb (h)    where h is not null;
create index if not exists edital_emb_h on public.edital_emb (h) where h is not null;

create or replace function public.pca_item_texto_mudou() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.descricao is distinct from old.descricao or new.classificacao_nome is distinct from old.classificacao_nome then
    delete from public.pca_emb where pca_item_id = new.id;
    delete from public.avaliacoes_pca where pca_item_id = new.id;
  end if;
  return new;
end $$;

drop trigger if exists t_pca_item_texto on public.pca_itens;
create trigger t_pca_item_texto after update of descricao, classificacao_nome on public.pca_itens
  for each row execute function public.pca_item_texto_mudou();

-- vetores ja calculados para os hashes pedidos (um por hash)
create or replace function public.vetores_prontos(p_hashes uuid[])
returns table(h uuid, emb text)
language sql stable security definer set search_path = public, extensions set statement_timeout = '30s' as $$
  select distinct on (x.h) x.h, x.emb::text from (
    select e.h, e.emb::text emb from public.pca_emb e where e.h = any(p_hashes)
    union all
    select e.h, e.emb::text from public.edital_emb e where e.h = any(p_hashes)
  ) x order by x.h
$$;
revoke all on function public.vetores_prontos(uuid[]) from public, anon, authenticated;

-- uso do Gemini pelo site (Cloudflare): so usuario logado, valores limitados
create or replace function public.registrar_uso_ia(p_fase text, p_modelo text, p_in int, p_out int, p_ok boolean default true)
returns void language sql security definer set search_path = public as $$
  insert into public.ia_uso (fase, modelo, chamadas, ok, limite, falhas, tokens_in, tokens_out)
  select left('site_' || coalesce(p_fase, ''), 40), left(coalesce(p_modelo, ''), 60), 1,
         case when p_ok then 1 else 0 end, 0, case when p_ok then 0 else 1 end,
         greatest(0, least(coalesce(p_in, 0), 2000000)), greatest(0, least(coalesce(p_out, 0), 200000))
  where auth.uid() is not null
$$;
revoke all on function public.registrar_uso_ia(text, text, int, int, boolean) from public, anon;
grant execute on function public.registrar_uso_ia(text, text, int, int, boolean) to authenticated;
