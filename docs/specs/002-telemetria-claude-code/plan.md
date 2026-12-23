# Plano técnico — Spec 002 Telemetria do Claude Code na stack local

## 0. Conformidade com a Constituição

| Artigo | Status | Observação |
|---|---|---|
| I — Idioma (código EN, comentários PT-BR) | ✅ | Nomes de serviço, uid, queries e configs em inglês; comentários e docs em PT-BR |
| II — Simplicidade / Clean Code | ✅ | Dois componentes novos, cada um justificado: Collector (filtro de privacidade, fila em disco e roteamento por sinal) e Tempo (único destino possível para traces; Prometheus e Graylog não guardam traces) |
| III — Arquitetura (dependências, banco por serviço) | ✅ | Cada backend com o próprio armazenamento; integração só por OTLP e scrape |
| IV — Segurança (Keycloak, OWASP, LGPD, segredos) | ✅ | Loopback, SSO do Grafana, input do Graylog com TLS e token no `.env`, privacidade em duas barreiras (RN-01 a RN-03) |
| V — Testes inclusos / Quality Gate | ✅ | Cada tarefa traz lint, teste unitário ou smoke; fora do Sonar pelo ADR-0001 item 9 (infra), como o resto do projeto |
| VI — Observabilidade (logs, correlação, health) | ✅ | Health check no Collector e no Tempo; métricas próprias dos dois no Prometheus; logs do container pelo driver já usado |
| VII — Confiabilidade (timeouts, idempotência, outbox) | ✅ | Timeouts e retry com backoff nos exportadores; fila em disco com limite; provisionamento do Graylog idempotente |
| VIII — Dados (migrations, expand/contract, UTC) | ✅ | Sem banco relacional; horários em UTC (OTLP) |
| IX — Contratos (OpenAPI, versão, ProblemDetails) | ✅ | Contrato é o OTLP padrão (v1); sem API própria |
| X/XI — Fluxo e conduta | ✅ | Branches DEV-NNN nos três repositórios; nada aplicado nem mesclado antes do "turbinar" |

## 1. Visão da solução

O Claude Code exporta os três sinais por OTLP/HTTP para um **OpenTelemetry Collector** que escuta só em `127.0.0.1:4318`.
O Collector apaga os atributos proibidos (RN-01 a RN-03) e roteia: **métricas** ficam expostas em um endpoint que o
Prometheus raspa; **eventos** (logs OTLP) vão por gRPC ao input OpenTelemetry do **Graylog**, com fila em disco; **traces**
vão por gRPC ao **Tempo**, também com fila em disco. O Grafana ganha o datasource Tempo e o dashboard
`claude-code-weekly`. O Claude Code passa a exportar por um bloco `env` no settings versionado do `claude-config`.

```mermaid
flowchart LR
  CC[Claude Code] -->|OTLP/HTTP 127.0.0.1:4318| COL[otel-collector]
  COL -->|":8889 scrape"| PROM[(Prometheus)]
  COL -->|"OTLP/gRPC + token, fila em disco"| GL[(Graylog: index set ClaudeCode)]
  COL -->|"OTLP/gRPC, fila em disco"| TEMPO[(Tempo)]
  GRAF[Grafana] --> PROM
  GRAF -->|opensearch-proxy| GL
  GRAF --> TEMPO
```

## 2. Componentes afetados

| Repositório / arquivo | Mudança | Padrão aplicado (problema que resolve) |
|---|---|---|
| `workspace-grafana/docker-compose.telemetry.yml` (novo, projeto `grafana-telemetry`) | Serviços `otel-collector` (contrib 0.167.0) e `tempo` (3.1.2), volumes da fila e dos blocos, redes `telemetry-metrics` e `traces`. Fica na raiz para ler o `.env` do projeto | Projeto compose próprio, como `grafana-metrics`: sobe e cai sem depender do Grafana |
| `workspace-grafana/telemetry/otel-collector.yaml` (novo) | Receiver OTLP HTTP; `memory_limiter` primeiro; `redaction` (lista de permitidos, *fail-closed*); nas métricas, `transform` tira o `session.id`; exporters `prometheus`, `otlp_grpc/graylog`, `otlp_grpc/tempo`, com lotes e fila em disco no próprio exporter; extensões `health_check`, `file_storage` e `bearertokenauth` | Pipes and filters: privacidade e roteamento num só ponto |
| `workspace-grafana/telemetry/tempo.yaml` (novo) | Modo monolítico, armazenamento local, receiver OTLP gRPC, `block_retention: 720h` em `backend_worker` e `backend_scheduler` (Tempo 3), gerador de métricas desligado, `usage_report` desligado | — |
| `workspace-grafana/docker-compose.traces.yml` (novo) | Override que põe o Grafana na rede `traces` | Mesmo padrão do override do RabbitMQ: o Grafana sobe sem a telemetria |
| `workspace-grafana/prometheus/docker-compose.claude.yml` (novo) e `prometheus.yml` | Override que põe o Prometheus na rede `telemetry-metrics`; jobs `claude-code` (Collector `:8889`), `otel-collector` (`:8888`) e `tempo` (`:3200`) | Override: sem a telemetria, só esses alvos ficam `up == 0` |
| `workspace-grafana/provisioning/datasources/tempo.yaml` (novo) | Datasource Tempo (uid `tempo`) | — |
| `workspace-grafana/provisioning/datasources/graylog-opensearch.yaml` e `opensearch-proxy/guard.js` | Prefixo `claudecode` no index pattern e na allowlist do proxy (o `lint-repo.sh` confere que as duas listas são iguais) | Mantém a allowlist estrita do ADR-0004 |
| `workspace-grafana/provisioning/dashboards/claude-code/weekly.json` (novo) e `providers.yaml` | Dashboard `claude-code-weekly` em pasta própria (sem ACL: ver seção 5) | Dashboard como código |
| `workspace-grafana/scripts/smoke-telemetry.sh` (novo), `lint-repo.sh`, `tests/` | Smoke ponta a ponta (`--queue` testa a fila em disco), teste das configs (`tests/telemetry/`), teste do dashboard (`tests/dashboards/claude-code-weekly.test.sh`) e regra `[query-type]` do lint por datasource | — |
| `graylog/provisioning/provision.sh` e `scripts/smoke-test.sh` | Input "OpenTelemetry gRPC (Claude Code)" com TLS 1.3 e token obrigatório, tipos de campo fixos (`cost_usd` double, tokens e `duration_ms` long), index set `ClaudeCode` (prefixo `claudecode`, `LOG_RETENTION_DAYS`) e stream "Claude Code - Telemetria" | Provisionamento idempotente existente |
| `graylog/scripts/generate-env.sh` e `.env.example` | Variáveis `OTEL_INPUT_TOKEN` (o `generate-env.sh` do `workspace-grafana` copia o valor) e `OTEL_INPUT_TLS_KEY` (chave do input); CA e certificado públicos em `certs/` (fora do git, legível pelo provisioner, que roda como `nobody`) | Segredo só no `.env` |
| `claude-config/settings/settings.json` e `tests/` | Bloco `env` do Claude Code e teste que garante RN-01/RN-02 | Configuração versionada |

## 3. Modelo de dados

Sem banco relacional. Destinos e retenção:

| Sinal | Destino | Retenção | Observação |
|---|---|---|---|
| Métricas (`claude_code.*`) | Prometheus (TSDB existente) | 30 dias (já configurado) | Collector guarda os contadores por até 8 dias (`metric_expiration: 192h`) para cobrir dias com o Prometheus desligado |
| Eventos (`user_prompt`, `api_request`, `api_error`, `tool_result`, `tool_decision`) | Graylog, index set `ClaudeCode` | 30 a 35 dias (`LOG_RETENTION_DAYS`) | Fonte dos totais da semana |
| Traces (`claude_code.interaction`, chamadas ao modelo, ferramentas, hooks) | Tempo (volume próprio) | 720 h | Beta; volume revisado em ~2 semanas |
| Fila em disco do Collector | Volume `otel-queue` | até a entrega ou o limite | Limite de tamanho por exportador (valor definido na T02, ordem de 256 MB) |

## 4. Contratos

### Variáveis do Claude Code (bloco `env` em `claude-config/settings/settings.json`)

| Variável | Valor | Motivo |
|---|---|---|
| `CLAUDE_CODE_ENABLE_TELEMETRY` | `1` | Liga a exportação |
| `CLAUDE_CODE_ENHANCED_TELEMETRY_BETA` | `1` | Traces (beta); remover desliga só os traces (US-05) |
| `OTEL_METRICS_EXPORTER` / `OTEL_LOGS_EXPORTER` / `OTEL_TRACES_EXPORTER` | `otlp` | Os três sinais pelo Collector |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` | — |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://127.0.0.1:4318` | Loopback (RN-05) |
| `OTEL_LOG_TOOL_DETAILS` | `1` | Nomes reais (RN-02) |
| `OTEL_METRICS_INCLUDE_ACCOUNT_UUID` | `false` | Ids de conta desligados na origem (RN-03) |
| `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` | `cumulative` | O padrão do Claude Code é delta; o exporter `prometheus` só acumula deltas contíguos, e uma sessão nova ou um reinício quebraria os totais |
| `OTEL_LOG_USER_PROMPTS`, `OTEL_LOG_RAW_API_BODIES`, `OTEL_LOG_TOOL_CONTENT` | ausentes | RN-01; o teste do `claude-config` falha se aparecerem com valor diferente de `0` |

O exporter `prometheus` mantém `send_timestamps: false` (padrão), para o Prometheus não descartar amostras como antigas.

### Collector

| Porta | Onde | Uso |
|---|---|---|
| `4318` OTLP/HTTP | `127.0.0.1` no host | Entrada do Claude Code |
| `8889` | rede `telemetry-metrics` | Métricas do Claude Code para o Prometheus |
| `8888` | rede `telemetry-metrics` | Métricas internas do Collector (fila, descartes, erros de exportação) |
| `13133` | interna | Health check |

O receiver gRPC (`4317`) não é publicado: o Claude Code usa HTTP.

## 5. Segurança

- **Lista de permitidos no Collector** (processor `redaction`, `allow_all_keys: false`, `summary: silent`): vale para os
  atributos de recurso, de escopo, de evento, de span e de métrica nos três pipelines. Só passam os atributos sem conteúdo
  (nomes, contadores, durações, tipos e status: lista fechada em `telemetry/otel-collector.yaml`, confirmada com dados
  reais na T07). Ficam de fora, entre outros, `prompt`, `prompt_text`, `user_prompt`, `user.email`, `user.id`,
  `user.account_uuid`, `user.account_id`, `organization.id`, `tool_parameters`, `tool_input`, `error`, `file_path`,
  `full_command`, `bash_command` e `vcs.*`. Por ser *fail-closed*, atributo novo de versão futura é descartado até entrar
  na lista. O lint confere que nenhum atributo proibido está na lista, e o smoke envia todos eles e confere a ausência.
- **Corte na origem**: ids de conta desligados por variável (seção 4); o e-mail não tem variável e depende do Collector.
- **Exposição**: só `127.0.0.1:4318` no host; Tempo, `8888`, `8889` e o input do Graylog só em redes Docker `internal`.
  Ameaça aceita: um processo local pode enviar telemetria falsa (máquina de um só usuário; sem token, porque o token iria
  para o settings versionado).
- **Graylog**: input com TLS 1.3 (certificado de uma CA local gerada pelo `generate-env.sh` do graylog; a chave da CA é
  descartada) e bearer token obrigatório (`OTEL_INPUT_TOKEN`, no `.env` dos dois projetos), sem porta publicada, alcançado
  pela rede `observability`. O TLS é exigido pela extensão `bearertokenauth`, que não envia token por canal aberto.
- **Grafana**: datasource Tempo sem credencial (rede interna). Sem ACL na pasta: no Grafana OSS qualquer usuário consulta
  qualquer datasource por `/api/ds/query` (ADR-0001/0004), então a proteção é o que o Collector deixa gravar.
- **STRIDE resumido**: *Spoofing/Tampering* na entrada (aceito, loopback); *Information disclosure* (remoção de atributos na
  origem e no Collector); *DoS* por volume (`memory_limiter`, `mem_limit`, fila com limite, retenção); *Elevation* (containers sem
  root e sem capabilities).

## 6. Observabilidade

- Collector e Tempo com health check no compose; métricas internas raspadas pelo Prometheus (fila, descartes, falhas de
  exportação, spans entregues), expostas com o sufixo `_total` da convenção do Prometheus (`without_type_suffix: false`).
  O painel "Spans por dia" (média diária) usa essas métricas e serve à revisão de 2 semanas.
- Logs dos dois containers em `json-file` com rotação (10 MB × 3), sem GELF: a stack fica sempre ligada e não pode
  depender do Graylog de pé; falhas de entrega aparecem no painel "Perdas na coleta".
- Sem alertas novos (fora de escopo).

**Painéis do `claude-code-weekly` (últimos 7 dias, títulos em PT-BR)**

| Painel | Fonte | Consulta (resumo) |
|---|---|---|
| Custo (US$), Sessões, Falhas | Graylog | soma de `cost_usd` dos `api_request` (descrição explica RN-06); sessões distintas nos `user_prompt`; `tool_result` com `success:false` |
| Tempo ativo | Prometheus | `claude_code_active_time_seconds_total` |
| Custo por modelo | Graylog | soma de tokens por tipo e de `cost_usd` dos `api_request`, por `model` |
| Custo por dia | Graylog | soma diária de `cost_usd` |
| Skills, Subagentes | Prometheus | `claude_code_cost_usage_USD_total` e `claude_code_token_usage_tokens_total` por `skill_name` e por `query_source`/`agent_name` (os eventos não trazem skill nem subagente) |
| Tarefas longas (10) | Tempo | TraceQL `claude_code.interaction` ordenado por duração |
| Ferramentas | Graylog | p95 de `duration_ms` e execuções dos `tool_result` por `tool_name` |
| Falhas por tipo | Graylog | contagem de `tool_result` com `success:false` por `tool_name` e `error_type` |
| Erros de API | Graylog | contagem de `api_error` por `model` e `status_code` |
| Spans por dia, Fila do Collector, Perdas na coleta | Prometheus | métricas internas do Collector (`otelcol_*_total`, `otelcol_exporter_queue_size`) |

Todas as consultas excluem os dados sintéticos do smoke (`service.version 0.0.0-smoke`, `model smoke-*`). Nomes reais dos
campos e dos spans: `docs/reference.md`, "Telemetria do Claude Code".

## 7. Estratégia de testes

| Cenário (US/RN) | Estático (lint) | Unitário | Smoke/E2E |
|---|---|---|---|
| US-01 caminho feliz | imagens com digest, compose válido | — | `smoke-telemetry.sh`: envia OTLP sintético e confere Graylog, Tempo e Prometheus |
| US-01 Graylog fora / reinício | — | — | `smoke-telemetry.sh --queue`: desconecta o Collector da rede `observability`, envia, reinicia o Collector, reconecta e confere a entrega sem duplicar |
| US-02 / RN-01–03 | lint confere a lista de atributos na config | teste do `claude-config` (variáveis) | smoke envia todos os atributos proibidos e confere a ausência nos três destinos |
| US-03 | `lint-dashboards.sh` (agregações, sem painel `logs`, sem campo pessoal) | `tests/dashboards/claude-code-weekly.test.sh` | smoke confere que o dashboard carrega com dados sintéticos |
| US-03 Tempo fora | — | — | smoke com o Tempo parado: só o painel de traces falha |
| US-04 | lint confere `block_retention: 720h` e o limite da fila | — | smoke do Graylog confere `P30D`/`P35D` no index set `ClaudeCode` |
| US-05 | — | — | smoke sem traces: métricas e eventos chegam |
| US-06 | — | — | CI verde nos três repositórios; roteiro de aplicação revisado |
| Proxy (ADR-0004) | `lint-repo.sh` (listas iguais) | `guard.test.mjs`: `claudecode_*` permitido, outros prefixos negados | `smoke-proxy.sh` |

## 8. Riscos

| Risco | Prob. | Impacto | Mitigação |
|---|---|---|---|
| Campos do input OpenTelemetry do Graylog 7.2 com nomes diferentes do esperado | Média | Médio | T07 conferiu com dados reais (nomes em `docs/reference.md`); o smoke falha se o campo mudar |
| Rede `observability` ausente no boot (Graylog nunca subiu ou foi removido) impede o Collector de subir | Baixa | Alto | Ordem de subida no README; o smoke detecta; a rede é a mesma de que o Grafana já depende |
| Volume de traces maior que o esperado | Média | Médio | Retenção de 720 h, painel de volume, revisão em ~2 semanas, US-05 |
| Fila em disco cheia com o Graylog desligado por dias | Baixa | Baixo | Limite de tamanho, métrica de descarte no Prometheus |
| `scripts\export.ps1` do `claude-config` sobrescreve o settings do repositório com o da máquina (sem o `env`) | Média | Baixo | O bloco `env` fica na branch DEV-NNN até a aplicação; o roteiro avisa para não rodar o export nessa branch antes de aplicar |
| Atributo novo com conteúdo sensível em versão futura do Claude Code | Baixa | Alto | Lista de permitidos (*fail-closed*): o atributo novo é descartado até ser aprovado |
| Atributo útil novo descartado pela lista de permitidos | Média | Baixo | Na atualização do Claude Code, conferir o changelog da telemetria e incluir o atributo por PR (nota no README) |
| Mudança de nome de métrica/evento no beta | Média | Baixo | Teste do dashboard e smoke apontam a quebra |

## 9. Decisões (ADRs)

- ADR-0006: Telemetria do Claude Code com OpenTelemetry Collector e Tempo na stack local — Proposto

## 10. Roteiro de aplicação (só com o "turbinar" liberado)

1. Graylog: mesclar a branch, `generate-env.sh` (gera `OTEL_INPUT_TOKEN`), `provision.sh`, smoke.
2. workspace-grafana: copiar o `OTEL_INPUT_TOKEN` para o `.env`, subir `grafana-telemetry`, os overrides do Prometheus e do
   Grafana, rodar `smoke-telemetry.sh` e `smoke-proxy.sh`.
3. claude-config: mesclar a branch e rodar `scripts\install.ps1 -DryRun`, depois sem `-DryRun`; abrir uma sessão nova do
   Claude Code e conferir os dados no dashboard.
4. Registrar a data de início no `summary.md` e marcar a revisão de volume para ~2 semanas depois.
