# Histórico de Clima Dinâmico (RMBH)

Pipeline de dados ponta a ponta: a **API Open-Meteo** alimenta continuamente um
banco analítico em **SQL Server 2025** (star schema), com a coleta orquestrada
pelo **Apache Airflow** numa VPS Linux e painel final em **Power BI**. Cobre
Ibirité, Belo Horizonte e municípios vizinhos da RMBH, de 1940 até hoje.

Projeto de portfólio: ingestão de uma fonte real e viva, modelagem dimensional,
administração do banco, orquestração, qualidade de dados e BI. As telas do
painel estão em [Painel Power BI](#painel-power-bi).

## Estado

| Etapa | Situação |
|---|---|
| VPS Contabo (Ubuntu 24.04): SSH só por chave, firewall `ufw` | concluída |
| Acesso ao banco e ao Airflow só pela rede privada Tailscale | concluída |
| SQL Server 2025 Developer, `max server memory` = 4 GB | concluída |
| Modelagem: star schema, 2 dimensões + 4 fatos | concluída |
| Backfill histórico 1940 → hoje (~4,5 milhões de linhas horárias, ~190 mil diárias) | concluído |
| Orquestração com Airflow 3: incremental de hora em hora, histórico diário | em operação |
| Backup diário com verificação, cópia no Google Drive e restore testado | em operação |
| Alerta de falha das DAGs pelo Telegram | em operação |
| Deploy por Git: a VPS roda um clone deste repositório | concluído |
| Checagens de qualidade: completude, nulos, faixas de valores e atualidade | em operação |
| Foto diária da previsão, para medir o erro por antecedência | em operação |
| Dias análogos por busca vetorial (tipo `VECTOR` do SQL Server 2025) | em operação |
| Dicionário de dados gerado das descrições gravadas no banco | concluído |
| Painel Power BI de 5 páginas, lendo só as views do schema `bi` | concluído |

## Arquitetura

```
                 ┌───────────────────────── VPS Ubuntu 24.04 ──────────────────────────┐
                 │                                                                     │
 Open-Meteo ─────┼─▶ ingestao.py ──▶ stg_* ──MERGE──▶ fact_* / dim_*   (SQL Server)    │
 /v1/archive     │       ▲                                  │                          │
 /v1/forecast    │       │ dispara                          ├─▶ vet_* (busca vetorial) │
                 │       │                                  └─▶ views do schema bi ────┼──▶ Power BI
                 │   Airflow 3                                                         │
                 │     clima_incremental   horária: 3 checagens + foto da previsão     │
                 │     clima_historico     diária: ERA5, atualidade, dias análogos     │
                 │     manutencao_backup   diária: BACKUP ─▶ VERIFYONLY ─▶ rclone ─────┼──▶ Google Drive
                 │     falha em qualquer tarefa ───────────────────────────────────────┼──▶ Telegram
                 │       │ estado interno                                              │
                 │       ▼                                                             │
                 │   PostgreSQL (metadados do Airflow)                                 │
                 └───────────────────────────── Tailscale ─────────────────────────────┘
                                                    │
                                    SSMS · Power BI · interface do Airflow
```

## Modelo de dados

```
                 dim_municipio                      dim_data
                (municipio_id)                      (data_id)
                       |                                |
        +--------------+----------------+---------------+--------------+
        |              |                |               |              |
fact_clima_historico_hora   fact_clima_historico_dia   fact_clima_atual_hora   fact_clima_atual_dia
      /v1/archive                /v1/archive               /v1/forecast            /v1/forecast
    município x dia x hora     município x dia        município x dia x hora    município x dia
```

Quatro fatos, não uma: **origem** (reanálise histórica × modelo de previsão) e
**grão** (hora × dia) são dimensões diferentes do problema.

* **Grão separado** — somar/mediar linhas horárias e diárias na mesma tabela
  distorce qualquer agregação, porque a contagem de linhas por município/dia
  seria diferente entre os dois tipos de registro.
* **Origem separada** — não é só metadado. As profundidades de solo *mudam* entre
  as fontes: o ERA5 (histórico) mede camadas de 0-7 / 7-28 / 28-100 / 100-255 cm,
  o modelo de previsão mede temperatura em 0 / 6 / 18 / 54 cm e umidade em
  0-1 / 1-3 / 3-9 / 9-27 / 27-81 cm. Além disso o forecast traz medidas que o
  archive não tem (visibilidade, índice UV, probabilidade de chuva) e seus valores
  são *revisados* a cada coleta, enquanto a reanálise é estável.

Em volta das quatro: `fact_previsao_snapshot_dia` guarda a foto diária da
previsão ([abaixo](#foto-diária-da-previsão)), as tabelas `vet_*` fazem a
[busca de dias análogos](#dias-análogos-busca-vetorial) e as `etl_*` controlam a
carga. Cada tabela e cada coluna estão descritas no
[dicionário de dados](docs/dicionario_dados.md), gerado das descrições gravadas
no próprio banco (`MS_Description`): o texto mora junto do schema, e o documento
não se edita à mão.

### Decisões de modelagem

* `dim_data.data_id` é `AAAAMMDD` (*smart key*): inteiro pequeno, legível e já
  ordenado. Carregada de 1940 (início do ERA5) a 2035 (folga para previsões).
* **Tudo em português**, incluindo as colunas de medida (`temperatura_2m`,
  `rajada_vento_10m`, `evapotranspiracao_et0`). Sem acento: nome acentuado é
  válido no SQL Server, mas atrapalha script, driver e exportação — o rótulo com
  acento é trabalho do Power BI. O preço dessa escolha é o de-para em
  [`ingestao/nomes.py`](ingestao/nomes.py), fonte única da tradução: variável
  nova pedida à API precisa ser cadastrada lá, senão a carga a ignora em
  silêncio. `verificar_mapeamento.py` existe para acusar esse esquecimento.
* `DECIMAL` em vez de `FLOAT`: os valores chegam com 1-3 casas decimais e somas de
  chuva/radiação precisam ser exatas e reproduzíveis.
* PK composta pelas chaves naturais (`municipio_id, data_id[, hora]`), sem
  surrogate nas fatos — é o que torna a carga **idempotente**: reprocessar o mesmo
  período atualiza a linha em vez de duplicá-la.
* Índice extra `(data_id, municipio_id)` cobre o filtro típico do painel
  ("um período, todos os municípios"), oposto à ordem da PK.
* **Fuso dos dados**: a API é chamada com `timezone=America/Sao_Paulo`, que na
  Open-Meteo equivale a **UTC-3 fixo** — verificado em 2018-11-04, virada do
  antigo horário de verão: a série voltou com 24 horas, sem hora repetida nem
  faltante. Por isso `(data_id, hora)` é chave segura.
* `eh_previsao` nas tabelas de clima atual separa o que já foi observado do que
  ainda é projeção — permite medir, depois, o **erro da previsão** contra o
  realizado. É um gancho de análise que sai de graça do desenho.

## Escopo geográfico (fase 1)

Ibirité, Belo Horizonte, Contagem, Betim, Nova Lima e Sabará. Códigos IBGE
conferidos na API de localidades do IBGE; coordenadas e altitude na API de
geocoding da própria Open-Meteo. Os seis caem em pontos de grade distintos da
reanálise, então cada município tem série própria — conferido nos dados: nos
dias com chuva, Belo Horizonte e Betim registram o mesmo total em só 6% deles.
Expansível: basta inserir
linhas em `dim_municipio` — nada mais no schema depende da lista.

## Ingestão

Dois modos, um script:

```bash
python ingestao.py backfill        # /v1/archive, 1940 -> hoje, ano a ano, retomável
python ingestao.py incremental     # /v1/forecast, últimos 7 dias + 16 à frente
```

* **Carga idempotente.** Cada lote vai para uma `stg_*` e entra na tabela final
  por um único `MERGE` sobre a chave natural. Rodar de novo o mesmo período
  corrige as linhas, nunca duplica — é o que permite o incremental reescrever a
  semana anterior a cada hora, conforme a previsão vira realizado.
* **Backfill retomável.** `etl_backfill_ano` registra município × ano concluído;
  uma queda no meio dos 86 anos é retomada de onde parou. `etl_execucao` guarda
  o log de cada rodada, com status e contagem de linhas.
* **Ano corrente sempre aberto.** O ano em curso nunca é marcado como concluído
  (fica `parcial`): cada rodada pede à API só os dias novos que o ERA5 publicou,
  com 3 dias de sobreposição para absorver revisões da reanálise.
* **Três tipos de falha, três respostas.** Falha de rede e erro 5xx são
  temporários: espera exponencial e nova tentativa. Erro 429 é cota esgotada:
  espera 65 s uma vez (resolve o limite por minuto) e, se persistir, a execução
  para limpa com status `parcial`. Qualquer outro 4xx é erro de parâmetro e
  falha na hora, sem insistir.
* **De-para explícito e verificado.** As colunas estão em português e as
  variáveis da API em inglês; `nomes.py` liga os dois lados, e a ingestão carrega
  o que tiver tradução *e* coluna correspondente.
  `python ingestao/verificar_mapeamento.py` confere esse encaixe offline, contra
  as amostras de payload em `docs/`, e acusa três defeitos distintos: variável
  sem tradução, tradução sem coluna, e coluna órfã.

### O que custou o backfill (medido)

Uma chamada = 1 ano × 6 municípios × 36 variáveis horárias → 10 MB de JSON,
52.560 linhas horárias e 2.190 diárias, em **11,2 s** rodando na VPS (chamada da
API + staging + `MERGE`).

**O limite não foi tempo, foi cota.** Na Open-Meteo uma requisição vale 1
chamada como base, mas conta como várias quando passa de 10 variáveis ou 2
semanas de período. Cada ano de backfill custou **≈ 876 chamadas**; com o plano
gratuito (10.000/dia) couberam ~11 anos por dia, e os 86 anos levaram **~8 dias**
de execuções agendadas, cada uma avançando até a cota acabar e retomando na
seguinte.

## Orquestração com Airflow

Duas DAGs de coleta e uma de manutenção. A coleta incremental é a DAG
[`clima_incremental`](airflow/dags/clima_incremental.py):

* roda no minuto 10 de cada hora, **no horário de Brasília**
  (`DEFAULT_TIMEZONE=America/Sao_Paulo`);
* `max_active_runs=1`: duas execuções nunca se sobrepõem, mesmo que uma atrase;
* 2 novas tentativas com 5 minutos de intervalo, somadas às novas tentativas que
  a própria ingestão já faz contra a API;
* uma tarefa `BashOperator` que executa a ingestão no ambiente Python dela — o
  Airflow tem o seu próprio, e as dependências dos dois não se misturam;
* três checagens de qualidade em paralelo logo depois da carga — completude,
  nulos e faixas de valores (abaixo) — e, se a de faixas falhar, uma tarefa que
  guarda no log as linhas que quebraram;
* com as três verdes, a foto diária da previsão (abaixo): só carga validada vira
  histórico de previsão.

### Checagem de completude

A tarefa `checar_completude` é um `SQLCheckOperator` que roda
[`checar_completude.sql`](airflow/dags/sql/checar_completude.sql) com um login só
de leitura. Ela conta, para cada município, as linhas gravadas desde o início da
última execução incremental e exige 552 — (7 dias passados + 16 de previsão) ×
24 horas. Devolve uma linha só: 1 passa, qualquer outra coisa falha a tarefa.

* **Parte da `dim_municipio`, não da fato**, com `LEFT JOIN` e o filtro de data
  no `ON`: um município sem nenhuma linha aparece com 0 em vez de sumir do
  resultado. No `WHERE`, o filtro desfaria o `LEFT JOIN`.
* **Conta os municípios errados e compara com 0.** Comparar a soma das linhas com
  um total fixo deixaria um município com horas a menos compensar outro com
  horas a mais, e quebraria ao entrar um município novo.
* **Não filtra a execução por `status`.** Quando a cota da API acaba, a ingestão
  para limpa com status `parcial` e código de saída 0 — para o Airflow, tarefa
  verde. Filtrar `sucesso` faria a checagem conferir a carga anterior, completa,
  e o buraco passaria em silêncio.
* **Sem novas tentativas**: uma checagem que falha não melhora ao repetir.
* Testada nos três cenários: tudo certo, tudo faltando e **um município errado
  no meio dos certos** — o caso que uma lógica invertida deixa passar.

As duas checagens seguintes seguem o mesmo padrão: olham só a última carga,
contam o que está errado e comparam com 0, sem novas tentativas e testadas nos
mesmos três cenários.

### Checagem de nulos

A tarefa `checar_nulos` roda [`checar_nulos.sql`](airflow/dags/sql/checar_nulos.sql):
desfaz as 42 colunas de medida em linhas com `CROSS APPLY (VALUES …)` — cada valor
convertido para `SQL_VARIANT`, já que os tipos diferem — e conta os valores
preenchidos de cada coluna. Falha se alguma coluna vier **100% nula**.

* **Por que não "nenhum nulo"**: as 9 colunas de solo vêm nulas, legitimamente,
  nas últimas ~26 horas do horizonte de previsão. Exigir zero nulos daria alarme
  a toda hora; uma coluna inteira vazia é que indica defeito — campo renomeado na
  API, de-para quebrado.
* **Uma passada só pela tabela**, em vez de uma consulta por coluna.

### Checagem de faixas

A tarefa `checar_faixas` roda [`checar_faixas.sql`](airflow/dags/sql/checar_faixas.sql)
e devolve uma linha com uma coluna por família de regras (16 ao todo). Quando
falha, o log mostra a linha inteira, e dá para ver qual família quebrou.

* **Limites físicos vêm de recordes mundiais**, não do clima de BH: um valor real
  nunca passa deles, mas um erro de pipeline passa — temperatura em Kelvin, vento
  em outra unidade, coluna trocada no de-para. Plausibilidade regional fica fora
  da DAG, para não virar alarme no primeiro dia extremo.
* **Coerência entre colunas**: chuva + pancadas + neve = precipitação; radiação
  direta + difusa = ondas curtas; ponto de orvalho não passa da temperatura; o
  que chega ao chão não passa do que chega ao topo da atmosfera.
* **Tolerâncias medidas, não chutadas**: a exploração mostrou que o modelo de
  previsão chega a dar ponto de orvalho 0,7 °C acima da temperatura, e que as
  somas divergem por arredondamento na ponta do horizonte.

**Primeiro alarme real (12/11/2026).** A `coerencia_radiacoes` falhou às 00:10,
01:10 e 02:10, e passou sozinha a partir das 03:10. A staging é zerada a cada
carga e o `MERGE` sobrescreve a fato, então os valores daquelas horas já não
existiam para conferir. A investigação foi pelo que restou: na carga seguinte, a
maior divergência entre direta + difusa e ondas curtas era **0,00 em todos os 23
dias e nos 6 municípios**. O ruído normal é zero e a tolerância (1 W/m²) tem
folga total; o erro foi uma inconsistência transitória na própria Open-Meteo,
corrigida na fonte em ~3 horas. A regra ficou como estava, à espera de evidência.

**O alarme voltou (13/11/2026)** — e desta vez a carga com defeito foi capturada
numa tabela de investigação antes do `MERGE` seguinte. Para 26/11, 13 dias à
frente, e só em 4 dos 6 municípios, as horas das 06h às 09h vinham com **radiação
difusa 0 em plena manhã e direta maior que a total** (até 120 W/m² de diferença) —
fisicamente impossível, já que a direta é parte da total. A partir das 10h, tudo
voltava a fechar. Chamar a API direto, sem o pipeline, devolveu exatamente os
mesmos números: o defeito está na previsão de longo prazo da fonte.

Decisão: **as 4 coerências passaram a valer só até 3 dias à frente** (horas
realizadas e início da previsão); os limites físicos continuam valendo para
todas as linhas. Subir a tolerância foi descartado — com 120 W/m², a regra não
pegaria mais nada. Um erro do nosso pipeline (coluna trocada, unidade errada)
apareceria também no realizado, que segue coberto.

**Terceira vez (05/12/2026), agora na chuva.** `nao_negativos` e
`coerencia_precipitacao` falharam juntas numa sequência de horas e passaram
sozinhas. A API chamada direto já vinha limpa, e a consulta na fato depois da
carga seguinte voltou vazia: de novo, a evidência tinha sido sobrescrita. Como a
investigação de 13/11 dependeu de capturar a carga à mão, a captura virou parte
da DAG. A tarefa `detalhar_faixas` ([`detalhar_faixas.sql`](airflow/dags/sql/detalhar_faixas.sql))
só roda quando a checagem falha (`trigger_rule="one_failed"`). Ela grava no log
as linhas que quebraram, segundos depois da checagem e antes da próxima carga,
com regra, município, hora, tipo (previsto ou realizado), valor, limite e as
partes de cada soma. Ela espelha as 16 regras e usa a mesma conexão de leitura,
sem tabela nem login novo. Com a checagem verde, a tarefa fica *skipped*. A
próxima falha já chega com a resposta da pergunta que decide a regra: o defeito
está só na previsão (vira aviso) ou também no realizado (continua bloqueando)?

### Foto diária da previsão

A `fact_clima_atual_dia` é reescrita a cada hora: quando o dia chega, a previsão
feita para ele é sobrescrita pelo realizado. Sem guardar a previsão, "quanto ela
erra com 1, 3 ou 7 dias de antecedência" não tem resposta.

A tarefa `gravar_snapshot_previsao`
([`gravar_snapshot_previsao.sql`](airflow/dags/sql/gravar_snapshot_previsao.sql))
copia os 16 dias previstos para a
[`fact_previsao_snapshot_dia`](sql/10_fact_previsao_snapshot_dia.sql), com a
antecedência de cada um (0 a 15 dias):

* **Uma vez por dia, tentada toda hora.** A chave (data da coleta, município, dia
  previsto) com `NOT EXISTS` faz a primeira carga validada do dia gravar 96
  linhas (6 municípios × 16 dias) e as seguintes não fazerem nada. Se as
  checagens falharem à meia-noite, a foto sai na próxima hora que passar; o dia
  só se perde se as 24 falharem.
* **Só depois das três checagens.** Uma previsão com defeito na foto viraria, no
  painel, um erro de previsão que a fonte nunca cometeu.
* **A data da coleta vem do `dt_carga` dos dados**, não do relógio da tarefa: se
  a última carga for de ontem, a foto não grava dados de ontem com a data de hoje.
* **Login próprio**, que só lê a origem e só insere na tabela da foto.

O histórico de previsões começa no dia em que a tarefa entrou em produção, e é
ele que alimenta a página "Previsão × real" do painel.

**O painel achou um defeito da foto (05/12/2026).** Com 15 dias de antecedência,
a página mostrava erro da máxima perto de zero e acerto de chuva de 14%. A
consulta mostrou o motivo: desde o segundo dia, o último dia do horizonte é
gravado sem os valores diários, porque na carga das 00h10 a fonte ainda não o
entrega completo (às 14h, a API já devolve o dia inteiro). O erro de 15 dias
vinha de uma única previsão, e o acerto de chuva contava a previsão ausente como
"previu seco". A view passou a avaliar só previsão que existe, e o painel esconde
antecedência com menos de 5 previsões avaliadas. Tirar a foto com o dia completo
ficou no roteiro.

### Histórico

A DAG [`clima_historico`](airflow/dags/clima_historico.py) roda `ingestao.py
backfill` uma vez por dia, às 04h20 — longe do backup (03h30) e do incremental
(minuto 10). Ela substituiu o cron que fez a carga de 1940 em diante.

* **Uma vez por dia basta.** O cron rodava a cada 6 horas por causa da cota,
  durante os 86 anos de backfill. Com o histórico completo, cada execução pula os
  anos já carregados e busca só a ponta nova do ano corrente — alguns dias, uma
  fração da cota.
* **Sem `catchup` por ano.** O progresso já é controlado pela `etl_backfill_ano`;
  dar ao Airflow um controle paralelo do mesmo estado (uma execução por ano) só
  criaria duas fontes de verdade para discordar.
* **Troca sem sobreposição.** O cron e a DAG gravam na mesma staging, e duas
  cargas simultâneas misturariam as linhas. A ordem foi: conferir que nenhum
  backfill estava rodando, tirar a linha do crontab, e só então despausar a DAG.

A tarefa `checar_atualidade` roda
[`checar_atualidade.sql`](airflow/dags/sql/checar_atualidade.sql) depois da carga.
O ERA5 sai com atraso e a ingestão pede só até hoje − 6, então uma carga boa
deixa o último registro em hoje − 6; a checagem exige que nenhum município esteja
antes de **hoje − 7**, um dia de tolerância para atraso pontual da fonte.

* **Hora sem dado não conta.** Um dia que o ERA5 ainda não publicou pode chegar
  com as medidas nulas; o `MAX` só considera horas com `temperatura_2m`
  preenchida.
* **`MAX` de nada é `NULL`, não 0.** Diferente do `COUNT` da completude, o `MAX`
  de um município sem linhas devolve `NULL`, e `NULL < data` não é verdadeiro —
  sem um `IS NULL` explícito, o município vazio passaria como em dia. Um teste
  dedicado a esse caso confirmou a regra.
* **A checagem depende da carga** (`carregar >> checar`). Sem a dependência, as
  duas rodariam juntas e a checagem conferiria os dados de ontem — que, com um dia
  de tolerância, passariam.

Em paralelo com a checagem, `atualizar_vetores >> calcular_analogos` recalculam
os [dias análogos](#dias-análogos-busca-vetorial), com um login que só executa as
duas procedures.

### Backup

A DAG [`manutencao_backup`](airflow/dags/manutencao_backup.py) roda todo dia às
03h30, sem custo extra de hospedagem:

1. `BACKUP DATABASE … WITH INIT, COMPRESSION, CHECKSUM` — 1,1 GB de dados viram
   um arquivo de ~330 MB;
2. `RESTORE VERIFYONLY … WITH CHECKSUM` — confere o arquivo antes de confiar nele;
3. `rclone copy` para uma pasta no Google Drive;
4. limpeza por idade: 2 cópias na VPS, 7 no Drive.

Cada passo só roda se o anterior der certo — a limpeza nunca apaga cópia antiga
sem que a nova tenha chegado ao Drive.

* **`INIT`** evita que duas execuções no mesmo dia empilhem dois backups no mesmo
  arquivo (o `VERIFYONLY` conferiria só o primeiro).
* **`autocommit` e mensagens consumidas.** O SQL Server não aceita `BACKUP`
  dentro de transação, e manda o progresso como mensagens que o pyodbc precisa
  ler até o fim — senão a conexão pode fechar com o backup pela metade.
* **Restore testado de verdade**: uma cópia baixada do Drive foi restaurada como
  outro banco e conferida contra o original, contagem a contagem. Backup que
  nunca foi restaurado é só uma hipótese.

### Alerta de falha

Qualquer tarefa que falhe de vez, depois das novas tentativas, manda uma mensagem
pelo Telegram ([`comum/alertas.py`](airflow/dags/comum/alertas.py), ligado como
`on_failure_callback` em todas as DAGs). O envio tem tempo limite e uma segunda
tentativa, e o log registra só o tipo de erro — a mensagem de erro da biblioteca
traz a URL, e a URL traz o token do bot.

Limite conhecido: se a VPS ou o scheduler caírem, nenhuma tarefa roda e nenhum
alerta sai. Cobrir esse caso exige um monitor externo, que estranhe a *ausência*
de sinal.

### Infraestrutura

* **Metadados no PostgreSQL**, não no SQL Server: desde o Airflow 2.9 o SQL Server
  não é suportado como banco de metadados (as DAGs continuam lendo e gravando nele
  normalmente). O PostgreSQL escuta só em `localhost`.
* **`LocalExecutor` com `PARALLELISM=4`**: o padrão de 32 workers era exagero para
  uma ou duas tarefas por hora numa máquina de 8 GB.
* **Serviços do systemd** a partir de um único template,
  [`airflow/systemd/airflow@.service`](airflow/systemd/airflow@.service): cada
  componente (`api-server`, `scheduler`, `dag-processor`, `triggerer`) é uma
  instância que sobe no boot, reinicia em caso de falha e para por inteiro —
  sem deixar processos órfãos.
* **As DAGs vivem neste repositório** (`DAGS_FOLDER` aponta para o clone na VPS):
  uma DAG nova chega ao Airflow com `git pull`. O `.airflowignore` tira a pasta
  `comum/` (código compartilhado, sem DAG) da varredura.
* **Conexões e variáveis por ambiente** (`AIRFLOW_CONN_*`, `AIRFLOW_VAR_*` no
  `airflow.env`), não pela interface: ficam fora do banco de metadados e fora do
  Git. O driver ODBC vai em `hook_params` na própria tarefa.
* **Servidor no fuso de Brasília** (`America/Sao_Paulo`), o mesmo dos dados: a
  imagem da VPS veio no horário europeu, e a ingestão comparava horas de
  Brasília com o relógio da máquina para decidir o que era previsão.

## Dias análogos (busca vetorial)

O "método dos análogos" da meteorologia: para cada um dos próximos 7 dias
previstos, quais dias dos últimos 86 anos foram mais parecidos com ele, e o que
aconteceu logo depois deles. Usa o tipo `VECTOR` e a função `VECTOR_DISTANCE`
do SQL Server 2025.

* **Vetores de atributos, não embeddings de IA.** Cada município × dia vira um
  vetor de 6 dimensões que existem tanto no histórico quanto na previsão:
  máxima, mínima, chuva, horas de chuva, vento máximo e radiação
  ([`12_vetor_dias_analogos.sql`](sql/12_vetor_dias_analogos.sql)). A mecânica de
  busca é a mesma de um embedding; a origem dos números é outra.
* **Padronização por z-score.** Sem ela, a variável de faixa maior dominaria a
  distância. Chuva e horas de chuva passam antes por `LOG(1 + x)`: a distribuição
  é muito assimétrica (mediana de 0,3 mm por dia, média de 3,7 mm).
* **Régua congelada.** Médias e desvios foram calculados uma vez e gravados
  (`vet_regua`): o vetor do dia previsto precisa da mesma régua do histórico,
  senão os dois não são comparáveis.
* **Um análogo por ano, fora os últimos 30 dias.** No primeiro teste, 3 dos 10
  mais parecidos eram de 1963: a mesma onda de calor contada três vezes. E os
  dias recentes seriam o próprio episódio em curso
  ([`13_vet_analogos.sql`](sql/13_vet_analogos.sql)).
* **Busca exata, sem índice vetorial.** 7 dias × 6 municípios contra ~32 mil dias
  de histórico dão ~1,3 milhão de distâncias, calculadas em segundos. O índice
  DiskANN, ainda em preview, só faria sentido em outra escala.
* **O painel nunca vê o cálculo pela metade**: a procedure troca o resultado
  inteiro numa transação.

A exploração que embasou essas escolhas está em
[`analises/dias_analogos.sql`](analises/dias_analogos.sql).

## Painel Power BI

Cinco páginas, tema escuro próprio e uma segmentação de municípios sincronizada
entre elas. O relatório está versionado como projeto **PBIP**
([`powerbi/`](powerbi/)): o modelo em TMDL e as páginas em PBIR, texto puro que o
Git compara linha a linha. Uma mudança de medida aparece num diff, e dá para criar
um visual editando o JSON com o Power BI fechado.

**Agora**: a última hora observada, as próximas 48 horas (chuva e temperatura) e
os próximos 16 dias (chuva, máxima e mínima).

![Página Agora](docs/img/painel-1-agora.png)

**86 anos**: as faixas do aquecimento (uma barra por ano, colorida pela anomalia
contra a média de 1961–1990), a anomalia anual com média móvel de 10 anos e os
dias acima de 30 °C por década. Achado em Belo Horizonte: os anos 1960 tiveram
26 dias por ano acima de 30 °C, contra 8 e 9 nas décadas de 1970 e 1980. A
subida volta a partir dos anos 1990, e só 2020–2025 (27) passa dos anos 60. O
aquecimento é nítido na anomalia média, mas não é uma linha reta em todo
indicador.

![Página 86 anos](docs/img/painel-2-86-anos.png)

**Previsão × real**: o erro médio da máxima e da mínima por antecedência, o
acerto de chuva (previu 1 mm ou mais e choveu, ou previu seco e não choveu) e a
máxima prevista na véspera contra a realizada. Sai da
[foto diária da previsão](#foto-diária-da-previsão).

![Página Previsão × real](docs/img/painel-3-previsao-x-real.png)

**Análogos**: para o dia escolhido (de hoje a 6 dias à frente), os 10 dias mais
parecidos do histórico, quanto choveu nos 3 dias seguintes a cada um e de que
década eles vêm. "Hoje" é o dia do último cálculo, feito às 04h20 pela
`clima_historico`.

![Página Análogos](docs/img/painel-4-analogos.png)

**Pipeline**: a saúde da coleta, com taxa de sucesso, duração, últimas execuções
e uma grade dia × hora dos últimos 7 dias. A página mede a **carga**
(`etl_execucao`); as checagens de qualidade vivem no Airflow e avisam pelo
Telegram.

![Página Pipeline](docs/img/painel-5-pipeline.png)

* **O painel só lê views**, do schema `bi` ([`11_bi_views.sql`](sql/11_bi_views.sql)),
  nunca as tabelas. Mudar uma tabela não quebra o painel se a view mantiver o
  contrato; as agregações pesadas ficam no SQL Server (4,5 milhões de linhas
  horárias viram ~520 linhas anuais na página de 86 anos); e o login do painel
  enxerga só esse schema.
* **Janelas ancoradas na última leitura.** As 48 horas e os 16 dias são colunas
  calculadas a partir da última hora observada, não filtros relativos ao relógio:
  o painel mostra o que vem depois da última carga, não do momento em que alguém
  o abre.
* **Servidor em parâmetro** (`Servidor`), com o nome da VPS na Tailscale: o
  endereço não fica gravado no relatório.
* **Relações feitas à mão**, com a detecção automática desligada.
* **Crédito da fonte em todas as páginas**: Open-Meteo (CC BY 4.0) e reanálise
  ERA5.

## Acesso e segurança

* **Banco e Airflow fora da internet.** As portas 1433 (SQL Server) e 8080
  (interface do Airflow) só aceitam conexões pela interface da rede privada
  [Tailscale](https://tailscale.com). SSMS, Power BI e navegador conectam à VPS
  pela Tailscale.
* **SSH só por chave.** O login por senha está desligado em
  `/etc/ssh/sshd_config.d/00-hardening.conf`. O prefixo `00-` importa: a imagem
  da Contabo traz um `50-cloud-init.conf` com `PasswordAuthentication yes`, e no
  sshd vale a primeira ocorrência de cada diretiva — uma edição no arquivo
  principal era silenciosamente ignorada.
* **Nenhum segredo no repositório.** As senhas vivem só nos arquivos de ambiente
  da VPS (`.env` da ingestão e `airflow.env`, ambos `chmod 600` e fora do Git); o
  repositório traz apenas `.env.exemplo`.
* **Um login por função, com o mínimo de permissão.** As tarefas SQL do Airflow
  e o Power BI não usam o `sa`. As checagens rodam com um login que só lê
  (`db_datareader`). O backup usa um que só faz backup (`db_backupoperator`,
  mais `CREATE ANY DATABASE`, exigido pelo `RESTORE VERIFYONLY`). A foto da
  previsão usa um que só insere na tabela dela; os dias análogos, um que só
  executa as duas procedures; e o Power BI, um que só lê o schema `bi`. Os
  logins são criados à mão, com a senha fora dos scripts.
* **Acesso restrito ao Drive.** O rclone usa um app OAuth próprio, com o escopo
  `drive.file`: ele enxerga só os arquivos que ele mesmo criou, não o Drive
  inteiro.
* **Login do Airflow.** O Airflow 3 usa por padrão o `SimpleAuthManager`, que
  guarda a senha do administrador em texto num arquivo local (`chmod 600`). É
  aceitável aqui porque a interface só é alcançável pela rede privada; num
  ambiente compartilhado, o caminho seria um gerenciador de autenticação de
  verdade (FAB ou Keycloak).

## Passo a passo

**1. Acesso.** Instale o Tailscale na VPS e na máquina local, com a mesma conta,
e desative a expiração de chave da VPS no painel. No firewall da VPS:

```bash
sudo ufw allow in on tailscale0 to any port 1433 proto tcp && sudo ufw allow in on tailscale0 to any port 8080 proto tcp
```

**2. Schema.** No SSMS, conectado a `<IP_TAILSCALE_DA_VPS>`, execute os arquivos
de `sql/` em ordem numérica. Na VPS, o equivalente é
`export SA_PASSWORD='...' && ./sql/deploy.sh`. Os scripts 10, 11 e 13 dão
permissão a logins que se criam à mão antes (o comando está no cabeçalho de cada
um, com a senha como `<SENHA>`); sem o login, o script só avisa e segue.

**3. Código na VPS.**

```bash
git clone https://github.com/Pedro-Lelis/clima-rmbh.git ~/clima
```

**4. Ambiente da ingestão.** O Ubuntu 24.04 recusa `pip install` no Python do
sistema (PEP 668); o virtualenv isola as dependências do projeto:

```bash
sudo apt install -y python3-venv unixodbc-dev && cd ~/clima/ingestao && python3 -m venv .venv && ./.venv/bin/pip install -r requirements.txt
```

**5. Credenciais da ingestão.** A senha fica entre aspas simples no `.env`,
porque o arquivo é lido pelo shell:

```bash
cd ~/clima/ingestao && cp .env.exemplo .env && nano .env && chmod 600 .env
```

**6. Teste curto** — um ano só, valida a gravação de ponta a ponta:

```bash
cd ~/clima/ingestao && set -a && . ./.env && set +a && ./.venv/bin/python ingestao.py backfill --inicio 2025 --fim 2025
```

**7. Fuso da VPS.** A ingestão decide o que é previsão comparando as horas de
Brasília com o relógio da máquina — acerte-o para o mesmo fuso dos dados:

```bash
sudo timedatectl set-timezone America/Sao_Paulo
```

**8. Airflow.**

Banco de metadados — crie, no `psql` como usuário `postgres`, um usuário
`airflow` e um banco `airflow_meta` **com `OWNER airflow`** (a partir do
PostgreSQL 15, só o dono do banco cria tabelas no schema `public`):

```bash
sudo apt install -y postgresql
```

Instalação num ambiente próprio, com o arquivo de *constraints* oficial (as
versões testadas juntas):

```bash
mkdir -p ~/airflow && cd ~/airflow && python3 -m venv .venv && ./.venv/bin/pip install "apache-airflow[postgres]==3.3.2" --constraint "https://raw.githubusercontent.com/apache/airflow/constraints-3.3.2/constraints-3.12.txt"
```

O provider ODBC, para as tarefas que falam direto com o SQL Server:

```bash
~/airflow/.venv/bin/pip install apache-airflow-providers-odbc --constraint "https://raw.githubusercontent.com/apache/airflow/constraints-3.3.2/constraints-3.12.txt"
```

Configuração em `~/airflow/airflow.env` (`chmod 600`). A senha do PostgreSQL vai
**codificada para URL** (`@` vira `%40`, e assim por diante):

```
AIRFLOW_HOME=/home/<usuario>/airflow
AIRFLOW__CORE__EXECUTOR=LocalExecutor
AIRFLOW__CORE__PARALLELISM=4
AIRFLOW__CORE__LOAD_EXAMPLES=False
AIRFLOW__CORE__DAGS_FOLDER=/home/<usuario>/clima/airflow/dags
AIRFLOW__CORE__DEFAULT_TIMEZONE=America/Sao_Paulo
AIRFLOW__DATABASE__SQL_ALCHEMY_CONN='postgresql+psycopg2://airflow:<SENHA_CODIFICADA>@localhost:5432/airflow_meta'
AIRFLOW_CONN_CLIMA_SQLSERVER='{"conn_type":"odbc","host":"localhost","schema":"ClimaRMBH","login":"<LOGIN_LEITURA>","password":"<SENHA>","extra":{"TrustServerCertificate":"yes"}}'
AIRFLOW_CONN_CLIMA_SQLSERVER_BACKUP='{"conn_type":"odbc","host":"localhost","schema":"ClimaRMBH","login":"<LOGIN_BACKUP>","password":"<SENHA>","extra":{"TrustServerCertificate":"yes"}}'
AIRFLOW_CONN_CLIMA_SQLSERVER_SNAPSHOT='{"conn_type":"odbc","host":"localhost","schema":"ClimaRMBH","login":"<LOGIN_SNAPSHOT>","password":"<SENHA>","extra":{"TrustServerCertificate":"yes"}}'
AIRFLOW_CONN_CLIMA_SQLSERVER_VETOR='{"conn_type":"odbc","host":"localhost","schema":"ClimaRMBH","login":"<LOGIN_VETOR>","password":"<SENHA>","extra":{"TrustServerCertificate":"yes"}}'
AIRFLOW_VAR_TELEGRAM_TOKEN='<TOKEN_DO_BOT>'
AIRFLOW_VAR_TELEGRAM_CHAT_ID='<CHAT_ID>'
```

O token vem do @BotFather; o `chat_id`, de `getUpdates` na API do bot, depois de
mandar uma mensagem a ele. Com `token` no nome, o Airflow esconde o valor nos
logs.

Tabelas do Airflow e serviços:

```bash
set -a && . ~/airflow/airflow.env && set +a && ~/airflow/.venv/bin/airflow db migrate
```

```bash
sudo cp ~/clima/airflow/systemd/airflow@.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl enable --now airflow@api-server airflow@scheduler airflow@dag-processor airflow@triggerer
```

Toda DAG nova nasce pausada: dispare uma execução manual, confira o log da tarefa
e só então despause. Com `catchup=False`, despausar já dispara o último intervalo
agendado que passou.

Num banco novo, o histórico completo (1940 → hoje) sai pela própria
`clima_historico`: cada execução avança até a cota da API acabar e a seguinte
retoma pela `etl_backfill_ano`. Disparos manuais ao longo do dia aceleram a carga.

**9. Backup.** Pasta do SQL Server com o grupo `mssql` herdado pelos arquivos
novos (`2770`), e o usuário do Airflow no grupo, para a limpeza conseguir apagar
cópias antigas — os serviços do Airflow precisam ser reiniciados para ganhar o
grupo:

```bash
sudo mkdir -p /var/opt/mssql/backup && sudo chown mssql:mssql /var/opt/mssql/backup && sudo chmod 2770 /var/opt/mssql/backup && sudo usermod -aG mssql <usuario>
```

Depois, instale o rclone e crie com `rclone config` um remote `clima_drive` para
o Google Drive, usando um client ID próprio (o compartilhado do rclone esbarra
em cota) e o escopo `drive.file`.

**10. Power BI.** Com a Tailscale ligada, abra `powerbi/BI-ClimaRMBH.pbip` no
Power BI Desktop. Em *Transformar dados › Editar parâmetros*, ponha em `Servidor`
o nome da VPS na Tailscale. Na primeira atualização, escolha a credencial de
*Banco de dados* com o login do painel.

**11. Atualizações.** Toda mudança chega pelo Git:

```bash
cd ~/clima && git pull
```

DAGs e checagens novas entram sozinhas; se o arquivo do systemd mudou, copie de
novo e rode `daemon-reload`.

## Lições aprendidas

* **`SELECT … INTO` copia nulabilidade, mas não `DEFAULT`** — as stagings
  nasceram com `dt_carga NOT NULL` sem default, e a primeira carga falhou.
* **`fast_executemany` deduz o tipo pela primeira linha** — um `NULL` ali faz o
  driver assumir texto. Resolvido declarando os tipos com `setinputsizes`.
* **Cota de API pode ser ponderada** — o gargalo do backfill foi a cota, não o
  tempo.
* **`NULL` não é zero** — as primeiras horas de 1940 vêm nulas nas variáveis
  acumuladas (chuva, radiação, rajada). Trocar por 0 registraria dia seco num dia
  chuvoso.
* **Processos de um terminal não sobrevivem ao terminal** — o `airflow standalone`
  deixou 32 workers órfãos ao fechar a sessão SSH, e eles ignoravam `SIGTERM`.
  Serviços do systemd resolvem isso por construção.
* **O fuso do servidor faz parte dos dados** — com a VPS no horário europeu, a
  ingestão marcava como previsão horas que já tinham passado em Brasília.
* **Checagem precisa ser testada falhando** — e não só com tudo certo ou tudo
  errado: uma versão com a lógica invertida passava nesses dois testes e
  aprovava a carga com um município faltando.
* **Alarme que tocou se investiga antes de mexer na regra** — a checagem de
  faixas falhou, passou sozinha e voltou. Medir a folga mostrou divergência zero
  nos dados normais; capturar a carga e chamar a API direto provou que o erro
  estava na fonte. A correção foi restringir *onde* a regra vale, não afrouxar
  a tolerância.
* **Checagem que falha precisa guardar a evidência** — com staging zerada e
  `MERGE` sobrescrevendo, o dado que disparou o alarme some na carga seguinte.
  Depois da terceira vez, a captura virou tarefa da DAG (`detalhar_faixas`).
* **Tolerância pode esconder uma dependência faltando** — sem `carregar >>
  checar`, a checagem de atualidade rodaria antes da carga e aprovaria os dados
  de ontem, porque um dia de atraso está dentro da regra.
* **Troca de agendador: desliga o antigo antes de ligar o novo** — um intervalo
  sem nenhum dos dois não custa nada; os dois juntos gravando na mesma staging,
  sim.
* **Credencial compartilhada tem cota compartilhada** — o client ID padrão do
  rclone devolvia erro de cota no Google; com um app OAuth próprio, o envio
  passou.
* **Trabalho de painel também se versiona** — uma página inteira do Power BI se
  perdeu sem ser salva, e nem o AutoRecovery tinha a versão boa. Com o relatório
  em PBIP no Git, ela foi refeita por arquivo, e nenhuma mudança fica mais fora
  do histórico.
* **Aviso de log também erra** — todo log de tarefa SQL avisa que o driver ODBC
  veio no extra da conexão, e não veio. O código do provider mostrou o defeito:
  o aviso disparava sempre que o driver *não* vinha do extra (corrigido no
  provider ODBC 4.13.2). Quem decide é o código, não a mensagem.
* **Commit publicado não se edita** — corrige-se com um commit novo.

## Ressalva sobre os dados

Open-Meteo entrega **reanálise e modelo numérico** em grade de ~9-25 km, não
leitura de estação física no ponto exato do município. É o dado certo para série
histórica longa e homogênea, e o rodapé de cada página do painel cita a fonte e a
reanálise.

## Roteiro

**V1 concluída:** coleta, qualidade, backup, alerta, dias análogos, dicionário e
painel.

**Operação:** monitor externo, para avisar se a própria VPS parar · login
próprio para a ingestão, com permissão só nas tabelas que ela grava · uma coleta
por hora, garantida (a página Pipeline mostrou horas com duas execuções) · tabela
de quarentena para as linhas que falharem nas checagens · foto da previsão com o
16º dia completo (hoje ele sai vazio às 00h10) · provider ODBC 4.13.2, quando
sair.

**Fase 2:** API para servir os dados, em container Docker · avaliação do Metabase
como alternativa ao Power BI · extensão com qualidade do ar (PM2.5, PM10, ozônio,
pólen).

## Estrutura

```
sql/        DDL numerado + deploy.sh: 01..09 banco e carga · 10 foto da previsão
            11 views do Power BI · 12-13 dias análogos · 99 dicionário de dados
ingestao/   open_meteo.py (API) · nomes.py (de-para) · banco.py (staging + MERGE)
            ingestao.py (CLI) · verificar_mapeamento.py · .env.exemplo
airflow/    dags/clima_incremental.py · clima_historico.py · manutencao_backup.py
            dags/sql/checar_completude.sql · checar_nulos.sql · checar_faixas.sql
                     detalhar_faixas.sql · checar_atualidade.sql
                     gravar_snapshot_previsao.sql
            dags/comum/alertas.py · systemd/airflow@.service
powerbi/    BI-ClimaRMBH.pbip (modelo TMDL + relatório PBIR) · tema_clima_escuro.json
analises/   consultas de exploração (nulos com SQL dinâmico, dias análogos)
docs/       dicionario_dados.md (gerado) · gerar_dicionario_dados.sql
            amostras de payload da API · img/ (telas do painel)
```
