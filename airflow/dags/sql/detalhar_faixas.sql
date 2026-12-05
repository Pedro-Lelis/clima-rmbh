/* Detalhe da checar_faixas: so roda quando ela falha (trigger_rule one_failed) e
   devolve as linhas da ultima carga incremental que quebraram alguma regra, para
   o log desta tarefa guardar a evidencia.

   Por que existe: a checagem ja falhou duas vezes por erro passageiro da propria
   API (radiacao em 12-16/11/2026, precipitacao em 05/12/2026). Na hora seguinte a
   carga faz MERGE nas mesmas horas e a evidencia some - em 05/12 a consulta feita
   depois voltou vazia. Esta tarefa roda segundos depois da checagem, antes da
   proxima carga.

   Espelha a checar_faixas regra por regra (mesmas colunas, limites e janela).
   Cada linha do CROSS APPLY e uma coluna com o seu minimo e maximo; NULL de um
   lado = sem limite daquele lado (NOT BETWEEN vira < minimo OR > maximo). As
   coerencias viram uma diferenca com a tolerancia da checagem e so valem ate 3
   dias a frente. Mudou uma regra la, mude aqui.

   So leitura, mesma conexao das checagens. Tudo sai como texto para o log ficar
   legivel. No maximo 200 linhas: um erro do pipeline (unidade trocada, coluna
   trocada no de-para) quebraria as ~3.300 linhas da carga, e as primeiras ja
   mostram o padrao; total_violacoes traz o numero real. Se voltar vazio com a
   checagem falhando, a ultima carga nao trouxe linha nenhuma (ver completude). */
SELECT TOP (200)
    v.regra,
    v.coluna,
    m.nome                                                AS municipio,
    CONVERT(CHAR(16), fca.data_hora_local, 120)           AS data_hora_local,
    CASE fca.eh_previsao WHEN 1 THEN 'previsto' ELSE 'realizado' END AS tipo,
    CONVERT(VARCHAR(20), CAST(v.valor AS FLOAT))          AS valor,
    CASE WHEN v.minimo IS NULL THEN CONCAT('<= ', CAST(v.maximo AS FLOAT))
         WHEN v.maximo IS NULL THEN CONCAT('>= ', CAST(v.minimo AS FLOAT))
         ELSE CONCAT(CAST(v.minimo AS FLOAT), ' a ', CAST(v.maximo AS FLOAT))
    END                                                   AS limite,
    v.detalhe,
    COUNT(*) OVER ()                                      AS total_violacoes
FROM dbo.fact_clima_atual_hora fca
JOIN dbo.dim_municipio m
  ON m.municipio_id = fca.municipio_id
CROSS APPLY (VALUES
    -- limites fisicos (todas as linhas da carga)
    ('percentuais_0_100', 'umidade_relativa_2m',        fca.umidade_relativa_2m,        0,    100,  0, NULL),
    ('percentuais_0_100', 'cobertura_nuvens',           fca.cobertura_nuvens,           0,    100,  0, NULL),
    ('percentuais_0_100', 'cobertura_nuvens_baixa',     fca.cobertura_nuvens_baixa,     0,    100,  0, NULL),
    ('percentuais_0_100', 'cobertura_nuvens_media',     fca.cobertura_nuvens_media,     0,    100,  0, NULL),
    ('percentuais_0_100', 'cobertura_nuvens_alta',      fca.cobertura_nuvens_alta,      0,    100,  0, NULL),
    ('percentuais_0_100', 'probabilidade_precipitacao', fca.probabilidade_precipitacao, 0,    100,  0, NULL),
    ('temperaturas_ar',   'temperatura_2m',             fca.temperatura_2m,             -90,  60,   0, NULL),
    ('temperaturas_ar',   'ponto_orvalho_2m',           fca.ponto_orvalho_2m,           -90,  60,   0, NULL),
    ('sensacao_termica',  'sensacao_termica',           fca.sensacao_termica,           -100, 80,   0, NULL),
    ('temperaturas_solo', 'temperatura_solo_0cm',       fca.temperatura_solo_0cm,       -90,  100,  0, NULL),
    ('temperaturas_solo', 'temperatura_solo_6cm',       fca.temperatura_solo_6cm,       -90,  100,  0, NULL),
    ('temperaturas_solo', 'temperatura_solo_18cm',      fca.temperatura_solo_18cm,      -90,  100,  0, NULL),
    ('temperaturas_solo', 'temperatura_solo_54cm',      fca.temperatura_solo_54cm,      -90,  100,  0, NULL),
    ('umidade_solo_0_1',  'umidade_solo_0_1cm',         fca.umidade_solo_0_1cm,         0,    1,    0, NULL),
    ('umidade_solo_0_1',  'umidade_solo_1_3cm',         fca.umidade_solo_1_3cm,         0,    1,    0, NULL),
    ('umidade_solo_0_1',  'umidade_solo_3_9cm',         fca.umidade_solo_3_9cm,         0,    1,    0, NULL),
    ('umidade_solo_0_1',  'umidade_solo_9_27cm',        fca.umidade_solo_9_27cm,        0,    1,    0, NULL),
    ('umidade_solo_0_1',  'umidade_solo_27_81cm',       fca.umidade_solo_27_81cm,       0,    1,    0, NULL),
    ('pressoes',          'pressao_nivel_mar',          fca.pressao_nivel_mar,          870,  1085, 0, NULL),
    ('pressoes',          'pressao_superficie',         fca.pressao_superficie,         500,  1085, 0, NULL),
    ('vento',             'velocidade_vento_10m',       fca.velocidade_vento_10m,       0,    410,  0, NULL),
    ('vento',             'velocidade_vento_100m',      fca.velocidade_vento_100m,      0,    410,  0, NULL),
    ('vento',             'rajada_vento_10m',           fca.rajada_vento_10m,           0,    410,  0, NULL),
    ('direcao_vento',     'direcao_vento_10m',          fca.direcao_vento_10m,          0,    360,  0, NULL),
    ('direcao_vento',     'direcao_vento_100m',         fca.direcao_vento_100m,         0,    360,  0, NULL),
    ('nao_negativos',     'precipitacao',               fca.precipitacao,               0,    NULL, 0, NULL),
    ('nao_negativos',     'chuva',                      fca.chuva,                      0,    NULL, 0, NULL),
    ('nao_negativos',     'pancadas_chuva',             fca.pancadas_chuva,             0,    NULL, 0, NULL),
    ('nao_negativos',     'neve',                       fca.neve,                       0,    NULL, 0, NULL),
    ('nao_negativos',     'deficit_pressao_vapor',      fca.deficit_pressao_vapor,      0,    NULL, 0, NULL),
    ('nao_negativos',     'visibilidade',               fca.visibilidade,               0,    NULL, 0, NULL),
    ('nao_negativos',     'indice_uv',                  fca.indice_uv,                  0,    NULL, 0, NULL),
    ('nao_negativos',     'evapotranspiracao_et0',      fca.evapotranspiracao_et0,      0,    NULL, 0, NULL),
    ('nao_negativos',     'radiacao_direta',            fca.radiacao_direta,            0,    NULL, 0, NULL),
    ('nao_negativos',     'radiacao_difusa',            fca.radiacao_difusa,            0,    NULL, 0, NULL),
    ('nao_negativos',     'irradiancia_normal_direta',  fca.irradiancia_normal_direta,  0,    NULL, 0, NULL),
    ('nao_negativos',     'radiacao_ondas_curtas',      fca.radiacao_ondas_curtas,      0,    NULL, 0, NULL),
    ('radiacao_topo',     'radiacao_terrestre',         fca.radiacao_terrestre,         0,    1420, 0, NULL),
    ('insolacao',         'duracao_insolacao',          fca.duracao_insolacao,          0,    3600, 0, NULL),
    ('codigo_tempo',      'codigo_tempo',               fca.codigo_tempo,               0,    99,   0, NULL),

    -- coerencias (so ate 3 dias a frente): valor = diferenca, detalhe = as partes
    ('coerencia_precipitacao', 'chuva + pancadas + neve - precipitacao',
        (fca.chuva + fca.pancadas_chuva + fca.neve) - fca.precipitacao, -0.1, 0.1, 1,
        CONCAT('chuva=', fca.chuva, ' pancadas=', fca.pancadas_chuva, ' neve=', fca.neve,
               ' precipitacao=', fca.precipitacao)),
    ('coerencia_radiacoes', 'direta + difusa - ondas_curtas',
        (fca.radiacao_direta + fca.radiacao_difusa) - fca.radiacao_ondas_curtas, -1, 1, 1,
        CONCAT('direta=', fca.radiacao_direta, ' difusa=', fca.radiacao_difusa,
               ' ondas_curtas=', fca.radiacao_ondas_curtas)),
    ('coerencia_orvalho', 'ponto_orvalho - temperatura',
        fca.ponto_orvalho_2m - fca.temperatura_2m, NULL, 1.0, 1,
        CONCAT('orvalho=', fca.ponto_orvalho_2m, ' temperatura=', fca.temperatura_2m)),
    ('coerencia_radiacao_topo', 'ondas_curtas - terrestre',
        fca.radiacao_ondas_curtas - fca.radiacao_terrestre, NULL, 1, 1,
        CONCAT('ondas_curtas=', fca.radiacao_ondas_curtas, ' terrestre=', fca.radiacao_terrestre))
) v (regra, coluna, valor, minimo, maximo, so_3_dias, detalhe)
WHERE fca.dt_carga >= (SELECT TOP 1 dt_inicio
                       FROM dbo.etl_execucao
                       WHERE modo = 'incremental'
                       ORDER BY dt_inicio DESC)
  AND (v.so_3_dias = 0 OR fca.data_hora_local < DATEADD(DAY, 3, GETDATE()))
  AND (v.valor < v.minimo OR v.valor > v.maximo)
ORDER BY v.regra, m.nome, fca.data_hora_local, v.coluna;
