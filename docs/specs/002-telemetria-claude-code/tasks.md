# Tarefas — Spec 002 Telemetria do Claude Code na stack local

Legenda: `[P]` pode rodar em paralelo · cada tarefa = 1 PR pequeno · testes **sempre** inclusos (Art. V.1).
Branches: `workspace-grafana` em `DEV-009`; `graylog` e `claude-config` na próxima `DEV-NNN` livre de cada um.
**Nada é aplicado na máquina nem mesclado na `master`** antes do pacote "turbinar" (spec, US-06).

## Fase 1 — Destinos

- [x] **T01** [P] — Graylog: input OpenTelemetry gRPC, index set e stream (repositório `graylog`)
  - Arquivos: `provisioning/provision.sh` (input "OpenTelemetry gRPC (Claude Code)" com TLS 1.3 (CA local em `certs/`),
    bearer token obrigatório e sem porta publicada; tipos de campo fixos; index set `ClaudeCode`, prefixo `claudecode`, `LOG_RETENTION_DAYS`; stream "Claude Code - Telemetria"),
    `scripts/generate-env.sh`, `.env.example`, `README.md`
  - Confirmar na API do Graylog 7.2.2 o tipo exato do input (`/system/inputs/types`) antes de escrever o `ensure_input`.
  - Testes inclusos: `scripts/smoke-test.sh` — input em `RUNNING`, retenção `P30D`/`P35D` no `ClaudeCode`, envio sem token
    recusado, envio com token gravado no index set certo
  - Pronto quando: smoke do Graylog verde e provisionamento idempotente (rodar duas vezes não cria nada novo)

- [x] **T02** [P] — Stack `grafana-telemetry`: Collector e Tempo, com a remoção de atributos
  - Arquivos: `docker-compose.telemetry.yml`, `telemetry/otel-collector.yaml`, `telemetry/tempo.yaml`,
    `scripts/smoke-telemetry.sh`, `scripts/lint-repo.sh`
  - Imagens `otel/opentelemetry-collector-contrib` e `grafana/tempo` com tag e digest (ler as notas da versão);
    hardening igual ao do Prometheus; `mem_limit` somado ≤ 300 MB; só `127.0.0.1:4318` publicado
  - Testes inclusos: lint (digest, publicação só em loopback, lista de atributos da plan seção 5 presente em todos os
    pipelines e nenhum atributo proibido na lista de permitidos, `block_retention: 720h`, limite da fila); smoke envia evento, span e métrica sintéticos com todos os atributos
    proibidos e confere no Graylog, no Tempo e no Prometheus que eles não existem e que os permitidos ficaram (feito em
    `tests/telemetry/telemetry-config.test.sh` e `scripts/smoke-telemetry.sh`)
  - Pronto quando: `docker compose -f docker-compose.telemetry.yml up -d` saudável, lint e smoke verdes

## Fase 2 — Roteamento

- [x] **T03** — Collector → Graylog com fila em disco
  - Depende de: T01, T02
  - Arquivos: `telemetry/otel-collector.yaml` (exporter `otlp/graylog` com token por `${env:OTEL_INPUT_TOKEN}`, timeout,
    `retry_on_failure`, `sending_queue` com `file_storage`), compose (rede `observability`, volume `otel-queue`),
    `scripts/generate-env.sh`, `.env.example`, `scripts/smoke-telemetry.sh`
  - Testes inclusos: smoke — evento sintético chega ao `ClaudeCode` sem os atributos proibidos; `--queue`: desconecta o
    Collector da rede `observability`, envia, reinicia o Collector, reconecta e confere a entrega única com o horário
    original; fila cheia registra descarte sem travar
  - Pronto quando: smoke e `--queue` verdes

- [x] **T04** [P] — Métricas no Prometheus
  - Depende de: T02
  - Arquivos: `prometheus/docker-compose.claude.yml` (override, rede `telemetry-metrics`), `prometheus/prometheus.yml`
    (jobs `claude-code`, `otel-collector`, `tempo`), exporter `prometheus` no Collector (`metric_expiration: 192h`),
    `scripts/smoke-telemetry.sh`, `scripts/smoke-metrics.sh`
  - Testes inclusos: smoke — métrica sintética aparece no Prometheus sem rótulos proibidos; os três alvos `up == 1` com o
    override e `up == 0` sem ele, sem quebrar os jobs existentes
  - Pronto quando: `smoke-metrics.sh` e `smoke-telemetry.sh` verdes

- [x] **T05** [P] — Prefixo `claudecode` no datasource e no proxy somente leitura
  - Arquivos: `provisioning/datasources/graylog-opensearch.yaml`, `opensearch-proxy/guard.js`
  - Testes inclusos: `tests/unit/guard.test.mjs` (`claudecode_*` permitido; prefixos fora da lista continuam negados);
    `lint-repo.sh` (listas iguais); `smoke-proxy.sh`
  - Pronto quando: testes do guard, lint e smoke do proxy verdes

- [x] **T06** [P] — Grafana: datasource Tempo
  - Depende de: T02
  - Arquivos: `provisioning/datasources/tempo.yaml`, `telemetry/docker-compose.grafana-traces.yml` (override, rede `traces`)
  - Testes inclusos: smoke — datasource `tempo` saudável pela API do Grafana com o override; Grafana sobe normalmente sem
    o override (datasource indisponível, resto intacto)
  - Pronto quando: `smoke-test.sh` e `smoke-telemetry.sh` verdes

## Fase 3 — Dados reais e dashboard

- [x] **T07** — Conferir os nomes reais dos campos e spans
  - Depende de: T03, T04, T06
  - Como: uma sessão curta do Claude Code com as variáveis da plan seção 4 **só no shell daquele comando** (nada em
    `~/.claude`), contra a stack de pé
  - Arquivos: `docs/reference.md` (mapa dos campos no Graylog, nomes dos spans e das métricas, temporalidade), ajuste da
    regra de stream da T01 e da lista de atributos se aparecer atributo sensível novo
  - Testes inclusos: smoke passa a usar os nomes reais; nenhum atributo fora da lista de permitidos chega aos destinos
  - Pronto quando: mapa registrado e smoke verde com os nomes reais

- [x] **T08** — Dashboard `claude-code-weekly`
  - Depende de: T05, T07
  - Arquivos: `provisioning/dashboards/claude-code/weekly.json`, `provisioning/dashboards/providers.yaml` (pasta
    `Claude Code`, sem permissão de Viewer), `tests/dashboards/claude-code-weekly.test.sh`
  - Painéis e consultas: plan seção 6; títulos e descrições em PT-BR; vazio mostra "Sem dados no período"; descrição do
    custo explica RN-06
  - Testes inclusos: `lint-dashboards.sh`; teste do dashboard (uid, painéis esperados, só agregações, sem campo pessoal,
    datasources por uid); smoke abre o dashboard com dados sintéticos e com o Tempo parado
  - Pronto quando: lint, teste e smoke verdes e verificação visual do dashboard sem defeitos

## Fase 4 — Configuração do Claude Code e entrega

- [x] **T09** [P] — Bloco `env` no settings versionado (repositório `claude-config`)
  - Arquivos: `settings/settings.json` (variáveis da plan seção 4, inclusive `OTEL_METRICS_INCLUDE_ACCOUNT_UUID=false` e temporalidade `cumulative`), `tests/settings-telemetry.test.js`, `README.md`
    (aviso sobre o `export.ps1` antes da aplicação)
  - Testes inclusos: teste falha se `OTEL_LOG_USER_PROMPTS` ou `OTEL_LOG_RAW_API_BODIES` tiverem valor diferente de `0`,
    se o endpoint não for loopback ou se faltar alguma variável obrigatória
  - Pronto quando: testes do `claude-config` verdes; `~/.claude/settings.json` inalterado

- [ ] **T10** — Documentação e fechamento
  - Depende de: T01–T09
  - Arquivos: `README.md` (subida, ordem das redes, roteiro de aplicação), `CLAUDE.md` (comandos), `docs/adr/0006`,
    `docs/INDEX.md`, `summary.md` desta spec
  - Testes inclusos: `lint-repo.sh` (links e índice)
  - Pronto quando: CI verde nos três repositórios e revisão (`code-review-qa`) sem itens bloqueantes

## Definition of Done da feature

- [ ] Todos os critérios de aceite da spec cobertos por lint, teste ou smoke
- [ ] CI verde nos três repositórios (projeto fora do Quality Gate do Sonar pelo ADR-0001 item 9)
- [ ] Revisão via skill `code-review-qa` sem itens bloqueantes
- [ ] Nada aplicado em `~/.claude` nem mesclado na `master` antes do "turbinar"
