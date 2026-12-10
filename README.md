# Search vs. Shelf

**O que as mulheres buscam × o que o varejo de moda põe na arara.**
Pipeline de dados em Python e SQL Server que cruza 105 semanas de Google Trends com 1.606 peças de quatro varejistas (C&A, Renner, Hering, Shein), acompanhadas em duas coletas (08 e 10/12/2026), e responde: *a arara acompanha a busca?*

![pipeline](https://github.com/ttflavio/search-vs-shelf/actions/workflows/pipeline.yml/badge.svg)

| | |
|---|---|
| **Stack** | Python (pandas, pyodbc) · SQL Server (T-SQL, stored procedures, views) · Power BI · GitHub Actions |
| **Modelo** | Camadas raw → staging → estrela (2 fatos + 1 fato sem medida, 4 dimensões, uma delas SCD tipo 2) → marts |
| **Volume** | 1.606 produtos em 2 coletas · 20 termos × 105 semanas · ~3.700 linhas por carga |
| **Garantias** | Cargas idempotentes, 13 checagens de qualidade por execução, log de cada etapa, CI rodando o pipeline inteiro (duas coletas) em um SQL Server real |

## Resultado

**O gap** (busca dos últimos 6 meses × mesmo período do ano anterior; presença média nas lojas, só peças à venda):

| Termo | Busca | Presença média na arara | Leitura |
|---|---:|---:|---|
| barrel jeans | **+384%** | 0,3% (4 peças) | Maior gap: a busca explodiu, a arara quase não tem |
| saia de cetim | +21% | 0,5% | Busca subindo, arara fina |
| animal print | +13% | 0,5% | Busca subindo, arara fina |
| marrom chocolate | +14% | 10,2% | Alinhado: as lojas já estão no marrom |
| calça pantalona | −13% | 3,6% | Arara à frente da busca |
| vestido de linho | −19% | 1,6% | Arara à frente da busca |

**Duas coletas, as mesmas peças** (08 → 10/12/2026):

| Loja | Peças | Saíram do site | Esgotadas | Preço mudou |
|---|---:|---:|---:|---:|
| Renner | 400 | 22 | 5 | **115** (68 subiram, em média +18%; 48 baixaram, em média −15%) |
| Hering | 400 | 14 | **311** | 2 |
| C&A | 406 | 5 | 1 | 0 |
| Shein | 400 | 0 | – | – (só nome) |

- A Renner reprecifica rápido: 29% das peças acompanhadas mudaram de preço em dois dias.
- A Hering lista muito mais do que vende. A primeira coleta veio do sitemap e não registrava estoque, então contou peças esgotadas como arara. A segunda coleta revelou isso: desde então, estoque é uma medida (`in_stock`) e a presença na arara conta só peças à venda.
- Os números da busca mudaram entre as coletas (barrel jeans foi de +434% para +384%) porque o Google Trends reescala a série a cada consulta. Por isso `fact_search_weekly` é atualizada por `MERGE`: a coleta mais nova vence.

Consultas: `mart.v_gap`, `mart.v_shelf_changes`, `mart.v_product_two_snapshots`.

## Arquitetura

```mermaid
flowchart LR
    A[Catálogos públicos<br/>C&A · Renner · Hering · Shein] -->|svs.extract.catalogs| C[(CSV)]
    B[Google Trends<br/>BR · 24 meses] -->|svs.extract.trends| C
    C -->|pandas, tudo como texto| R[raw.*<br/>append-only, por carga]
    R -->|stg.usp_build_*<br/>tipagem, limpeza, dedup| S[stg.*]
    S -->|Python + regras em ref.*<br/>peça e termos de cada produto| S
    S -->|MERGE · SCD2| D[dw.*<br/>modelo estrela]
    D --> M[mart.*<br/>views analíticas]
    M --> P[Power BI]
    D --> Q[ops.*<br/>log + qualidade]
```

Cada execução vira uma linha em `ops.load_run`, cada etapa em `ops.step_log` (início, fim, linhas, erro) e cada checagem em `ops.quality_check`. Se uma checagem de severidade `error` falha, a execução termina como `failed` e o processo sai com código 1.

## Modelo dimensional

```mermaid
erDiagram
    dim_date ||--o{ fact_search_weekly : week
    dim_term ||--o{ fact_search_weekly : term
    dim_date ||--o{ fact_shelf_snapshot : snapshot
    dim_product ||--o{ fact_shelf_snapshot : product
    dim_brand ||--o{ fact_shelf_snapshot : brand
    dim_brand ||--o{ dim_product : sells
    dim_product ||--o{ fact_product_term : product
    dim_term ||--o{ fact_product_term : term
    dim_date ||--o{ fact_product_term : snapshot

    fact_search_weekly { int date_key PK int term_key PK tinyint interest }
    fact_shelf_snapshot { int snapshot_date_key PK int product_key PK int brand_key decimal price decimal list_price decimal discount_pct }
    fact_product_term { int snapshot_date_key PK int product_key PK int term_key PK int brand_key }
    dim_product { int product_key PK int brand_key nvarchar product_nk nvarchar garment decimal price date valid_from date valid_to bit is_current }
    dim_term { int term_key PK nvarchar term varchar group_label bit shelf_matchable }
    dim_brand { int brand_key PK nvarchar brand_name varchar data_source bit has_price }
    dim_date { int date_key PK date full_date smallint year tinyint iso_week date week_start }
```

| Tabela | Grão | Carga |
|---|---|---|
| `fact_search_weekly` | 1 termo × 1 semana | `MERGE` (o Trends reescala semanas antigas a cada coleta; a mais nova vence) |
| `fact_shelf_snapshot` | 1 produto × 1 data de coleta (snapshot periódico), com preço e `in_stock` | apaga e regrava a data da coleta |
| `fact_product_term` | 1 produto × 1 termo × 1 data (fato sem medida) | apaga e regrava a data da coleta |
| `dim_product` | 1 versão de um produto | **SCD tipo 2**: mudou nome, preço, cor ou peça → fecha a versão antiga (`valid_to`) e abre outra |
| `dim_brand`, `dim_term` | 1 marca / 1 termo | `MERGE` (tipo 1) |
| `dim_date` | 1 dia, 2024–2027 | gerada em SQL |

Por que estrela: as perguntas são sempre "medida × tempo × marca × termo". Os dois fatos compartilham `dim_date` e `dim_term`, então busca e arara se cruzam pelas mesmas chaves, sem tabela intermediária no Power BI.

## Decisões

- **Raw guarda texto, staging tipa.** O CSV entra como veio (`dtype=str`). `TRY_CONVERT` em staging decide o que é preço ou data; o que não converte fica visível nas checagens em vez de sumir na leitura.
- **Regras como dados.** As palavras-chave de cada termo e de cada peça estão em `ref.term_rule` e `ref.garment_rule`, carregadas de `data/seeds/`. Mudar uma regra é mudar um CSV, revisável no Git, e a próxima carga aplica.
- **Regex em Python, o resto em SQL.** O SQL Server só tem regex a partir da versão 2025, então a classificação por palavras-chave roda em Python sobre `stg.product` e grava o resultado em `stg.product_term`. Tipagem, deduplicação, dimensões, fatos e métricas ficam em T-SQL.
- **Idempotência.** Rodar a mesma carga duas vezes deixa o mesmo resultado (testado no CI): staging é reconstruída, dimensões usam `MERGE`/SCD2 por hash, fatos de snapshot são substituídos pela data.
- **Busca com base baixa não vira porcentagem.** Termos com média < 1 no ano anterior saem com `low_volume = 1` e sem variação (`quiet luxury` sairia como +95% sobre quase nada).
- **Painel fixo, não amostra nova.** A segunda coleta revisita as mesmas páginas (`svs.extract.revisit`). Uma amostra aleatória nova quase não repetiria produtos e não daria para comparar preço. Peça que some do site (404) sai da arara; peça esgotada continua listada, com `in_stock = 0`. Cada resultado (ok, esgotado, sumiu, erro de rede) fica num arquivo de status, para erro de rede nunca virar "saiu da arara".
- **Shein só pelo nome.** As páginas de produto pedem captcha; a coleta usa só o sitemap público (sem preço nem foto). Isso aparece em `dim_brand.data_source` e numa checagem de aviso.

## SQL em destaque

- `mart.v_search_momentum`: `ROW_NUMBER` para indexar semanas, médias condicionais por período, `RANK` por momentum.
- `mart.v_search_weekly`: média móvel de 4 semanas (`ROWS BETWEEN 3 PRECEDING`) e `LAG(…, 52)` para o mesmo ponto um ano antes.
- `mart.v_gap`: mediana com `PERCENTILE_CONT` como janela e classificação em quadrantes.
- `mart.v_share_of_shelf`: `CROSS JOIN` marca × termo para manter os zeros, que são o ponto do estudo.
- `mart.v_product_two_snapshots`: `FULL OUTER JOIN` entre as duas últimas coletas pela chave natural (o SCD2 dá chave nova a quem mudou).
- `dw.usp_load_dim_product`: SCD2 com `HASHBYTES('SHA2_256')` e transação.
- `ops.usp_run_quality_checks`: buracos na série semanal com `LAG`, sobreposição de vigência no SCD2, órfãos, volume mínimo por marca.

## Como rodar

Requisitos: Python 3.11+, SQL Server 2019+ (o Express serve) e o ODBC Driver 17 ou 18.

```bash
pip install -r requirements.txt
cp .env.example .env              # ajuste servidor e autenticação
python -m svs setup               # cria banco, schemas, tabelas, procedures, views, regras e calendário
python -m svs run --source data/sample   # amostra de 60 peças por loja (os dados completos não vão para o Git)
python -m svs run                        # sem --source: a coleta mais recente em data/raw/<aaaa-mm-dd>/
python -m svs report              # últimas execuções e a tabela do gap
pytest                            # testes de regras; o de integração roda se SVS_DATABASE terminar em _test
```

Coleta (lenta de propósito: respeita o robots.txt, 1 requisição a cada ~2 s):

```bash
# primeira coleta: amostra de cada loja
python -m svs.extract.catalogs cea 400 data/raw/2026-12-08/cea.csv
python -m svs.extract.trends data/raw/2026-12-08/trends.csv
# coletas seguintes: as mesmas peças de novo
python -m svs.extract.revisit data/raw/2026-12-08/cea.csv data/raw/2026-12-10/cea.csv
python -m svs run
```

**Power BI:** Obter dados → SQL Server → `localhost\SQLEXPRESS` / `SearchVsShelf` → views do schema `mart`.

## Limites

- Uma peça conta para um termo pelo nome, cor, categoria e composição, não pela foto. Peças com nome genérico ("Calça Feminina Preta") ficam de fora mesmo que sejam pantalona.
- Duas coletas com dois dias de intervalo: mostram reprecificação e qualidade da fonte, não tendência de longo prazo. A revisita acompanha só as peças da primeira coleta: lançamentos novos não entram.
- Google Trends é um índice 0–100 comparável só dentro de cada grupo de até 5 termos, não volume absoluto.
- Só páginas públicas, sem login e sem contornar bloqueio. Zara e Riachuelo bloqueiam leitura automática e ficaram de fora.

---

Flávio Netto · [portfólio](https://ttflavio.github.io/flavio-netto-portfolio/) · dados coletados em 08/12/2026 de páginas públicas, para estudo.
