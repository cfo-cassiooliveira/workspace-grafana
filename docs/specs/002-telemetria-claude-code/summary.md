# Resumo — Spec 002: Telemetria do Claude Code na stack local

**Objetivo**: coletar métricas, eventos e traces do Claude Code na stack local (Prometheus, Graylog e Tempo novo) e ter o
dashboard `claude-code-weekly` para a revisão semanal: tokens e custo, tarefas mais demoradas e erros de ferramenta.

**Decisões-chave** (Cassio, 22/12/2026) — ADR-0006 (Proposto)
- OpenTelemetry Collector só em `127.0.0.1:4318`; métricas → Prometheus, eventos → Graylog (gRPC + TLS + token, index set
  `ClaudeCode`), traces → Tempo (`720h`). Fila em disco para Graylog e Tempo. Collector e Tempo sempre ligados.
- Traces beta ligados, com revisão do volume ~2 semanas após a aplicação.
- Texto de prompt nunca coletado; nomes reais de skills e subagentes (`OTEL_LOG_TOOL_DETAILS=1`); Collector com lista de permitidos (fail-closed): comandos, caminhos,
  argumentos, e-mail e ids de conta apagados no Collector.
- Preparar sem aplicar: aplicação só com o pacote "turbinar" fechado (4 decisões do item 06 pendentes).

**Contratos/interfaces**: variáveis do Claude Code no `claude-config/settings/settings.json` (plan seção 4); projeto compose
`grafana-telemetry` (`docker-compose.telemetry.yml` + `telemetry/`); overrides `prometheus/docker-compose.claude.yml` e `docker-compose.traces.yml`;
datasource `tempo`; prefixo `claudecode` no datasource e no proxy; input "OpenTelemetry gRPC (Claude Code)" no Graylog.

**Estado das tarefas**: T01–T09 concluídas; T10 com docs e revisão feitas, falta o CI verde (depende de push). Tudo verificado localmente (branches `DEV-009` aqui, `DEV-015` no graylog,
`DEV-008` no claude-config), sem commit. Falta: aplicar na máquina com o "turbinar" e a revisão do volume de traces.

Detalhes: [spec.md](spec.md) · [plan.md](plan.md) · [tasks.md](tasks.md)
