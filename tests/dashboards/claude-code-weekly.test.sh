#!/usr/bin/env bash
# Teste estático do dashboard "Claude Code - Revisão semanal" (spec 002, T08): uid, período de 7 dias, só agregações,
# só os datasources provisionados, nenhum campo de conteúdo ou de identidade, dados do smoke excluídos, estado vazio em
# PT-BR, cobertura das perguntas da revisão semanal e nomes das métricas internas do Collector (com _total).
# Uso: ./tests/dashboards/claude-code-weekly.test.sh
# Usa o jq local ou, na falta dele, a imagem pinada ghcr.io/jqlang/jq via Docker (mesma do lint-dashboards.sh).
# shellcheck disable=SC2016  # "$" nas expressões do jq é variável do jq, não do shell.
FILE="provisioning/dashboards/claude-code/weekly.json"
set -euo pipefail

cd "$(dirname "$0")/../.."
JQ_IMAGE="ghcr.io/jqlang/jq@sha256:096b83865ad59b5b02841f103f83f45c51318394331bf1995e187ea3be937432"

# Executa o jq sobre o dashboard com o filtro recebido; devolve "true"/"false".
check() {
  if command -v jq >/dev/null 2>&1; then
    jq -r "$1" "$FILE"
  else
    MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W 2>/dev/null || pwd):/w:ro" -w /w "$JQ_IMAGE" -r "$1" "$FILE"
  fi
}

fail=0
# expect "<descrição>" '<filtro jq booleano>'
expect() {
  local result
  result="$(check "$2")"
  if [[ "$result" == "true" ]]; then echo "OK   $1"; else echo "FALHA $1"; fail=1; fi
}

[[ -f "$FILE" ]] || { echo "FALHA $FILE não existe"; exit 1; }

# Filtros reutilizados: consultas por datasource.
GL='[.panels[].targets[] | select(.datasource.uid == "graylog-opensearch")]'
PROM='[.panels[].targets[] | select(.datasource.uid == "prometheus") | .expr]'

expect "uid claude-code-weekly e título em PT-BR" '.uid == "claude-code-weekly" and .title == "Claude Code - Revisão semanal"'
expect "sem id, editable:false, sem variáveis (YAGNI), período padrão de 7 dias" '(has("id") | not) and .editable == false and (.templating.list | length) == 0 and .time.from == "now-7d" and .time.to == "now"'
expect "nenhum painel do tipo logs" '[.. | objects | select(.type? == "logs")] | length == 0'
expect "todo painel tem título e descrição" '(.panels | length) > 0 and all(.panels[]; (.title | length) > 0 and (.description | length) > 0)'
expect "só os datasources provisionados (graylog-opensearch, prometheus, tempo), no painel e na consulta" \
  'all(.panels[]; .datasource.uid as $p | ($p | IN("graylog-opensearch", "prometheus", "tempo")) and all(.targets[]; .datasource.uid == $p))'
expect "Graylog: só agregações (count, sum, percentiles), nunca raw_data/raw_document/logs" \
  "$GL"' | [.[].metrics[].type] | (length > 0) and all(. == "count" or . == "sum" or . == "percentiles")'
expect "Graylog: toda consulta tem agrupamento (date_histogram ou terms)" "$GL"' | all(.[]; (.bucketAggs | length) > 0)'
expect "Graylog: toda consulta filtra um evento do Claude Code e exclui o smoke" \
  "$GL"' | (length > 0) and all(.[]; (.query | test("^otel_attributes_event_name:[a-z_]+ ")) and (.query | contains("NOT otel_resource_attributes_service_version:\"0.0.0-smoke\"")))'
expect "Prometheus: custo e tokens sempre excluem o smoke (model!~\"smoke-.*\")" \
  "$PROM"' | map(select(test("claude_code_(cost|token)_usage"))) | (length > 0) and all(contains("model!~\"smoke-.*\""))'
expect "Tempo: TraceQL só do span de interação, sem o smoke" \
  '[.panels[].targets[] | select(.datasource.uid == "tempo")] | (length == 1) and all(.[]; .queryType == "traceql" and (.query | contains("name = \"claude_code.interaction\"")) and (.query | contains("resource.service.version != \"0.0.0-smoke\"")))'
# O nome do evento (user_prompt, api_error) sai antes da busca: é o tipo do evento, não um campo de conteúdo.
expect "nenhum campo de conteúdo ou de identidade nas consultas (prompt, comando, caminho, argumentos, mensagem de erro, e-mail, ids de conta)" \
  '[.panels[].targets[] | (.query, .expr, (.bucketAggs[]? | .field), (.metrics[]? | .field)) | strings | gsub("otel_attributes_event_name:[a-z_]+"; "") | select(test("prompt|full_command|command|file_path|tool_input|tool_parameters|response|user_(email|id)|email|organization|account|error(?!_type)"; "i"))] | length == 0'
expect "estado vazio em PT-BR em todos os painéis" 'all(.panels[]; .fieldConfig.defaults.noValue == "Sem dados no período")'
expect "painéis dentro da grade de 24 colunas" 'all(.panels[]; .gridPos.x + .gridPos.w <= 24 and .gridPos.w > 0)'
# Limites medidos com reticências de 320 a 1920 px: 1/4 de largura com a barra lateral fixa (1280-1366) e celular de 320.
expect "títulos sem corte: painéis de 1/4 de largura <= 12 caracteres, demais <= 17" \
  'all(.panels[]; (.title | length) <= (if .gridPos.w <= 6 then 12 else 17 end))'
expect "tabelas rolam na horizontal em vez de espremer colunas (largura mínima >= 80)" \
  'all(.panels[] | select(.type == "table"); .fieldConfig.defaults.custom.minWidth >= 80)'

# Cobertura das perguntas da revisão semanal (spec 002).
expect "cobre custo e tokens por modelo (eventos api_request)" \
  "$GL"' | any(.[]; (.query | startswith("otel_attributes_event_name:api_request ")) and ([.metrics[].field] | index("otel_attributes_cost_usd") and index("otel_attributes_input_tokens")))'
expect "cobre custo por skill e por subagente (métricas, únicas com essa atribuição)" \
  "$PROM"' | any(contains("sum by (skill_name)")) and any(contains("sum by (query_source, agent_name)"))'
expect "cobre erros de ferramenta (tool_result com success:false) e erros de API (api_error)" \
  "$GL"' | any(.[]; .query | contains("tool_result AND otel_attributes_success:false")) and any(.[]; .query | startswith("otel_attributes_event_name:api_error "))'
expect "cobre a saúde da coleta: fila, spans entregues ao Tempo e perdas" \
  "$PROM"' | any(. == "sum(otelcol_exporter_queue_size)") and any(contains("otelcol_exporter_sent_spans_total{exporter=\"otlp_grpc/tempo\"}")) and any(contains("otelcol_exporter_enqueue_failed_log_records_total"))'
expect "perdas somam os 10 contadores de falha do Collector, todos com _total e com 'or vector(0)'" \
  '[.panels[] | select(.title == "Perdas na coleta") | .targets[0].expr] | (length == 1) and (.[0] | [scan("otelcol_[a-z_]+")] | (length == 10) and all(endswith("_total"))) and (.[0] | [scan("or vector\\(0\\)")] | length == 10)'
expect "métricas internas do Collector sem o nome antigo (sem _total, exceto o gauge da fila)" \
  "$PROM"' | [.[] | scan("otelcol_[a-z_]+")] | all(endswith("_total") or . == "otelcol_exporter_queue_size")'

if [[ $fail -eq 0 ]]; then echo "claude-code-weekly: APROVADO"; else echo "claude-code-weekly: REPROVADO"; exit 1; fi
