#!/usr/bin/env bash
# Smoke test da telemetria do Claude Code (spec 002, ADR-0006): Collector + Tempo de pé, Graylog de pé.
# Envia pelo OpenTelemetry Collector real (127.0.0.1:4318) um evento, um span e uma métrica sintéticos carregando
# atributos proibidos (marcados FORBIDDEN) e confere:
#   1) portas: só 127.0.0.1:4318 publicada; Tempo sem porta no host; Collector saudável;
#   2) evento no Graylog, stream "Claude Code - Telemetria", só com atributos da lista de permitidos;
#   3) span no Tempo, só com atributos permitidos;
#   4) métrica no endpoint do Collector (:8889) sem session.id nem atributos proibidos;
#   5) input do Graylog recusa sem token, com token errado e sem TLS;
#   5b) num Prometheus DESCARTÁVEL (mesma imagem e prometheus.yml do stack de métricas; nada vaza para as séries reais):
#      jobs claude-code, otel-collector e tempo up e a métrica do teste raspada;
#   6) com --queue: Graylog inalcançável (rede desligada do Collector) + reinício do Collector: o evento fica na fila em
#      disco e chega uma vez só, com o horário original, quando a rede volta.
# A lista de permitidos é lida do telemetry/otel-collector.yaml (fonte única). Segredos nunca são impressos.
# Uso (na raiz do projeto): ./scripts/smoke-telemetry.sh [--queue]
# shellcheck disable=SC2016  # "$" nas expressões do jq é variável do jq, não do shell.
set -euo pipefail
exec < /dev/null

cd "$(dirname "$0")/.."

GRAYLOG_URL="${GRAYLOG_URL:-http://127.0.0.1:9000}"
OTLP_URL="${OTLP_URL:-http://127.0.0.1:4318}"
COMPOSE=(docker compose -f docker-compose.telemetry.yml)
HELPER_IMAGE="alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f"
JQ_IMAGE="ghcr.io/jqlang/jq@sha256:096b83865ad59b5b02841f103f83f45c51318394331bf1995e187ea3be937432"
PROMETHEUS_IMAGE="$(sed -n 's/^ *image: \(prom\/prometheus:.*\)$/\1/p' prometheus/docker-compose.metrics.yml)"
SMOKE_PROM="smoke-telemetry-prometheus"
TELEMETRYGEN_IMAGE="ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:v0.167.0@sha256:8225e72d80e3f065cfd3717486cbc43edcb47787f0363a4b2f0eca9ad05d4754"
STREAM_TITLE="Claude Code - Telemetria"
queue_mode=false
[[ "${1:-}" == "--queue" ]] && queue_mode=true

failures=0
run_id="smoke$(date +%s)$RANDOM"
work_dir="$(mktemp -d)"
collector=""
cleanup() {
  # Nunca deixa o Collector fora da rede do Graylog, mesmo se o teste da fila falhar no meio.
  if [[ -n "$collector" ]] && ! docker inspect -f '{{json .NetworkSettings.Networks}}' "$collector" 2>/dev/null | grep -q '"observability"'; then
    docker network connect observability "$collector" >/dev/null 2>&1 || true
  fi
  docker rm -f "$SMOKE_PROM" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

check() {
  local description="$1" ok="$2"
  if [[ "$ok" == "true" ]]; then echo "OK   ${description}"; else echo "FALHA ${description}"; failures=$((failures + 1)); fi
}
jqd() { docker run --rm -i "$JQ_IMAGE" "$@"; }
# Consulta HTTP de dentro de uma rede interna (sem porta no host). $1 = rede, $2 = URL.
probe() { docker run --rm --network "$1" "$HELPER_IMAGE" wget -qO- -T 10 "$2" 2>/dev/null || true; }

[[ -f .env ]] || { echo "Falta o .env (rode ./scripts/generate-env.sh)." >&2; exit 2; }
[[ -f ../graylog/.env ]] || { echo "Falta ../graylog/.env: suba o projeto graylog antes." >&2; exit 2; }
[[ -f ../graylog/certs/otel-ca.pem ]] || { echo "Falta ../graylog/certs/otel-ca.pem (rode o generate-env.sh do graylog)." >&2; exit 2; }
collector="$("${COMPOSE[@]}" ps -q otel-collector)"
tempo="$("${COMPOSE[@]}" ps -q tempo)"
[[ -n "$collector" && -n "$tempo" ]] || { echo "Suba a telemetria antes: ${COMPOSE[*]} up -d" >&2; exit 2; }

graylog_password="$({ grep -m1 '^GRAYLOG_ROOT_PASSWORD=' ../graylog/.env || true; } | cut -d= -f2- | tr -d '\r')"
[[ -n "$graylog_password" ]] || { echo "GRAYLOG_ROOT_PASSWORD não encontrado em ../graylog/.env." >&2; exit 2; }
(umask 077; printf 'user = "admin:%s"\n' "$graylog_password" > "${work_dir}/graylog.curlrc")
graylog_api() { curl -s --max-time 20 -K "${work_dir}/graylog.curlrc" -H 'Accept: application/json' "$@"; }

# Lista de permitidos do processor redaction (itens "- chave" logo abaixo de allowed_keys:).
allowed_json="$(awk '/allowed_keys:/{on=1; next} on && /^ *- /{sub(/^ *- */, ""); sub(/ *#.*/, ""); print; next} on && !/^ *#/ && NF{on=0}' \
  telemetry/otel-collector.yaml | jqd -Rsc 'split("\n") | map(select(length > 0))')"
check "lista de permitidos lida do otel-collector.yaml (> 50 chaves, sem user.email)" \
  "$(jqd --argjson a "$allowed_json" -n '($a | length) > 50 and ($a | index("user.email") | not)')"

now_ns="$(date +%s)000000000"
attr() { printf '{"key":"%s","value":{"stringValue":"%s"}}' "$1" "$2"; }
forbidden_attrs="$(attr user.email FORBIDDEN@example.com),$(attr user.id FORBIDDEN-user),$(attr user.account_uuid FORBIDDEN-uuid),$(attr organization.id FORBIDDEN-org),$(attr prompt FORBIDDEN-prompt),$(attr tool_parameters FORBIDDEN-params),$(attr tool_input FORBIDDEN-input),$(attr file_path FORBIDDEN-path),$(attr full_command FORBIDDEN-cmd),$(attr error FORBIDDEN-error-text),$(attr new.unknown.attribute FORBIDDEN-unknown)"
resource="{\"attributes\":[$(attr service.name claude-code),$(attr service.version 0.0.0-smoke),$(attr host.name FORBIDDEN-host),$(attr workspace.host_paths FORBIDDEN-paths)]}"

echo "== 1) Portas e saúde"
ports="$(docker port "$collector" | tr -d '\r')"
check "Collector publica só 127.0.0.1:4318" "$([[ "$ports" == "4318/tcp -> 127.0.0.1:4318" ]] && echo true || echo false)"
check "Tempo sem porta publicada no host" "$([[ -z "$(docker port "$tempo")" ]] && echo true || echo false)"
check "Collector saudável (health_check)" "$(probe telemetry-metrics http://otel-collector:13133/ | grep -q 'Server available' && echo true || echo false)"
check "Tempo pronto (/ready)" "$(probe traces http://tempo:3200/ready | grep -q ready && echo true || echo false)"

echo "== 2) Evento -> Graylog"
log_body() { # $1 = session.id, $2 = timeUnixNano
  printf '{"resourceLogs":[{"resource":%s,"scopeLogs":[{"scope":{"name":"com.anthropic.claude_code.events"},"logRecords":[{"timeUnixNano":"%s","body":{"stringValue":"claude_code.tool_result"},"attributes":[%s,%s,%s,%s,%s,%s,%s]}]}]}]}' \
    "$resource" "$2" "$(attr event.name tool_result)" "$(attr session.id "$1")" "$(attr tool_name Bash)" \
    "$(attr skill.name development)" "$(attr error_type timeout)" "$(attr success false)" "$forbidden_attrs"
}
send() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Content-Type: application/json' --data-binary @- "${OTLP_URL}$1"; }
check "Collector aceita o evento (HTTP 200)" "$([[ "$(log_body "$run_id" "$now_ns" | send /v1/logs)" == "200" ]] && echo true || echo false)"

# Espera o evento (índice near real-time); devolve o JSON da busca. $1 = session.id, $2 = segundos.
await_event() {
  local result=""
  for _ in $(seq 1 $(( $2 / 3 ))); do
    result="$(graylog_api -G "${GRAYLOG_URL}/api/search/universal/relative" --data-urlencode "query=otel_attributes_session_id:\"$1\"" \
      --data-urlencode range=900 --data-urlencode limit=10 --data-urlencode 'fields=*')"
    # Olha o total, não o id: a resposta repete a consulta, que já contém o id.
    grep -q '"total_results":[1-9]' <<<"$result" && { echo "$result"; return 0; }
    sleep 3
  done
  echo "$result"
}
event="$(await_event "$run_id" 60)"
stream_id="$(graylog_api "${GRAYLOG_URL}/api/streams" | jqd -r --arg t "$STREAM_TITLE" '.streams[] | select(.title == $t) | .id')"
# Campos de metadados do Graylog e do input OpenTelemetry (não vêm de atributo do Claude Code).
meta_re='^(_id|message|source|streams|timestamp|gl2_.*|otel_scope_.*|otel_time_unix_nano|otel_observed_time_unix_nano|otel_severity_.*|otel_trace_id|otel_span_id|otel_trace_flags|otel_log_record_flags)$'
graylog_report="$(jqd -c --argjson a "$allowed_json" --arg s "$stream_id" --arg re "$meta_re" '
  ($a | map(gsub("\\."; "_"))) as $ok | .messages[0].message // {} | . as $m
  | { found: (length > 0), in_stream: ((.streams // []) | index($s) != null),
      extra: [keys[] | select(test($re) | not)
              | select(((ltrimstr("otel_attributes_") as $k | $ok | index($k)) // (ltrimstr("otel_resource_attributes_") as $k | $ok | index($k))) == null
                       or (startswith("otel_attributes_") or startswith("otel_resource_attributes_") | not))],
      forbidden: (tostring | test("FORBIDDEN")),
      kept: ([.otel_attributes_tool_name, .otel_attributes_skill_name, .otel_attributes_error_type] == ["Bash", "development", "timeout"]) }' <<<"$event")"
check "evento chegou ao Graylog em até 60 s" "$(jqd '.found' <<<"$graylog_report")"
check "evento no stream '${STREAM_TITLE}'" "$(jqd '.in_stream' <<<"$graylog_report")"
check "nenhum valor FORBIDDEN gravado no Graylog (e-mail, ids de conta, prompt, comando, caminho, erro, host, desconhecido)" \
  "$(jqd '.forbidden | not' <<<"$graylog_report")"
check "todo campo otel_* do evento vem da lista de permitidos" "$(jqd '.extra == []' <<<"$graylog_report")"
check "ferramenta, skill e tipo de erro continuam no evento" "$(jqd '.kept' <<<"$graylog_report")"
desktop_id="${run_id}d"
log_body "$desktop_id" "$now_ns" | sed 's/"stringValue":"claude-code"/"stringValue":"claude-code-desktop"/' | send /v1/logs >/dev/null
check "evento do Claude Desktop (service.name claude-code-desktop) também cai no stream" \
  "$(await_event "$desktop_id" 60 | jqd --arg s "$stream_id" '(.messages[0].message.streams // []) | index($s) != null')"

echo "== 3) Span -> Tempo"
trace_id="$(openssl rand -hex 16)"
span_body="$(printf '{"resourceSpans":[{"resource":%s,"scopeSpans":[{"scope":{"name":"com.anthropic.claude_code.tracing"},"spans":[{"traceId":"%s","spanId":"%s","name":"claude_code.tool","kind":1,"startTimeUnixNano":"%s","endTimeUnixNano":"%s","attributes":[%s,%s,%s,%s,%s,%s,%s]}]}]}]}' \
  "$resource" "$trace_id" "$(openssl rand -hex 8)" "$now_ns" "$(( ${now_ns%000000000} + 2 ))000000000" \
  "$(attr span.type tool)" "$(attr tool_name Read)" "$(attr session.id "$run_id")" "$(attr user_prompt FORBIDDEN-user-prompt)" \
  "$(attr bash_command FORBIDDEN-bash)" "$(attr response.model_output FORBIDDEN-output)" "$forbidden_attrs")"
check "Collector aceita o span (HTTP 200)" "$([[ "$(send /v1/traces <<<"$span_body")" == "200" ]] && echo true || echo false)"
trace=""
for _ in $(seq 1 20); do
  trace="$(probe traces "http://tempo:3200/api/v2/traces/${trace_id}")"
  grep -q 'claude_code.tool' <<<"$trace" && break
  sleep 3
done
tempo_report="$(jqd -c --argjson a "$allowed_json" '
  [.. | objects | select(has("attributes")) | .attributes[]?.key] as $keys
  | { found: ($keys | length > 0), extra: ($keys - $a), forbidden: (tostring | test("FORBIDDEN")),
      kept: ($keys | index("tool_name") != null and index("span.type") != null) }' <<<"${trace:-{\}}")"
check "span chegou ao Tempo em até 60 s" "$(jqd '.found' <<<"$tempo_report")"
check "nenhum valor FORBIDDEN gravado no Tempo" "$(jqd '.forbidden | not' <<<"$tempo_report")"
check "todo atributo do span e do recurso vem da lista de permitidos" "$(jqd '.extra == []' <<<"$tempo_report")"
check "tool_name e span.type continuam no span" "$(jqd '.kept' <<<"$tempo_report")"

echo "== 4) Métrica -> endpoint do Collector (:8889)"
model="smoke-${run_id}"
metric_body="$(printf '{"resourceMetrics":[{"resource":%s,"scopeMetrics":[{"scope":{"name":"com.anthropic.claude_code"},"metrics":[{"name":"claude_code.token.usage","unit":"tokens","sum":{"aggregationTemporality":2,"isMonotonic":true,"dataPoints":[{"asDouble":123,"startTimeUnixNano":"%s","timeUnixNano":"%s","attributes":[%s,%s,%s,%s]}]}}]}]}]}' \
  "$resource" "$now_ns" "$now_ns" "$(attr type input)" "$(attr model "$model")" "$(attr session.id "$run_id")" "$forbidden_attrs")"
check "Collector aceita a métrica (HTTP 200)" "$([[ "$(send /v1/metrics <<<"$metric_body")" == "200" ]] && echo true || echo false)"
sleep 2
metrics="$(probe telemetry-metrics http://otel-collector:8889/metrics)"
series="$(grep -F "$model" <<<"$metrics" || true)"
check "série claude_code_token_usage com o modelo do teste exposta" "$(grep -q '^claude_code_token_usage' <<<"$series" && echo true || echo false)"
check "métrica sem session_id (cardinalidade) e sem valores FORBIDDEN" \
  "$([[ -n "$series" ]] && ! grep -qE 'session_id|FORBIDDEN' <<<"$series" && echo true || echo false)"
check "nenhum valor FORBIDDEN em nenhuma série do Collector (inclusive target_info)" \
  "$(! grep -q FORBIDDEN <<<"$metrics" && echo true || echo false)"
check "métricas internas do Collector expostas (:8888, fila e descartes)" \
  "$(probe telemetry-metrics http://otel-collector:8888/metrics | grep -q '^otelcol_exporter_queue_size' && echo true || echo false)"

echo "== 5) Input do Graylog recusa quem não tem token ou TLS"
tg() { MSYS_NO_PATHCONV=1 docker run --rm --network observability -v "$(cd ../graylog/certs && pwd -W 2>/dev/null || pwd)/otel-ca.pem:/ca.pem:ro" \
  "$TELEMETRYGEN_IMAGE" logs --otlp-endpoint graylog:4317 --logs 1 --timeout 5s --body "smoke-reject" "$@" 2>&1 || true; }
check "sem token: Unauthenticated" "$(tg --ca-cert /ca.pem | grep -q 'Unauthenticated' && echo true || echo false)"
check "token errado: Unauthenticated" "$(tg --ca-cert /ca.pem --otlp-header 'Authorization="Bearer wrong-token-smoke"' | grep -q 'Unauthenticated' && echo true || echo false)"
check "sem TLS: conexão recusada" "$(tg --otlp-insecure | grep -q 'Unavailable' && echo true || echo false)"

echo "== 5b) Prometheus descartável raspa os jobs da telemetria"
docker rm -f "$SMOKE_PROM" >/dev/null 2>&1 || true
MSYS_NO_PATHCONV=1 docker run -d --name "$SMOKE_PROM" --network telemetry-metrics --read-only --tmpfs /prometheus:uid=65534,gid=65534 \
  -v "$(pwd -W 2>/dev/null || pwd)/prometheus:/etc/prometheus:ro" "$PROMETHEUS_IMAGE" \
  --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus >/dev/null
prom_query() { docker run --rm --network "container:${SMOKE_PROM}" "$HELPER_IMAGE" wget -qO- -T 10 "http://127.0.0.1:9090/api/v1/query?query=$1" 2>/dev/null || true; }
up_jobs=""
for _ in $(seq 1 20); do
  up_jobs="$(prom_query 'up%7Bproject%3D%22claude-code%22%7D%3D%3D1' | jqd -c '[.data.result[]?.metric.job] | sort')"
  [[ "$up_jobs" == '["claude-code","otel-collector","tempo"]' ]] && break
  sleep 3
done
check "jobs claude-code, otel-collector e tempo up no Prometheus" "$([[ "$up_jobs" == '["claude-code","otel-collector","tempo"]' ]] && echo true || echo false)"
check "métrica do teste no Prometheus, com model e type, sem session_id" \
  "$(prom_query "claude_code_token_usage_tokens_total%7Bmodel%3D%22${model}%22%7D" | jqd '.data.result | length == 1
    and (.[0].metric | .type == "input" and (has("session_id") | not) and (tostring | test("FORBIDDEN") | not))')"
docker rm -f "$SMOKE_PROM" >/dev/null

if [[ "$queue_mode" == "true" ]]; then
  echo "== 6) Fila em disco: Graylog inalcançável + reinício do Collector"
  queued_id="${run_id}q"
  # Horário do evento 2 min no passado: prova que o Graylog grava o horário original, não o da entrega.
  past_s=$(( $(date +%s) - 120 ))
  docker network disconnect observability "$collector"
  check "Collector aceita o evento com o Graylog inalcançável (HTTP 200)" \
    "$([[ "$(log_body "$queued_id" "${past_s}000000000" | send /v1/logs)" == "200" ]] && echo true || echo false)"
  sleep 8
  docker restart "$collector" >/dev/null
  for _ in $(seq 1 20); do probe telemetry-metrics http://otel-collector:13133/ | grep -q 'Server available' && break; sleep 2; done
  check "evento ainda não entregue com o Graylog inalcançável" \
    "$(graylog_api -G "${GRAYLOG_URL}/api/search/universal/relative" --data-urlencode "query=otel_attributes_session_id:\"$queued_id\"" \
      --data-urlencode range=900 --data-urlencode limit=5 | jqd '.total_results == 0')"
  docker network connect observability "$collector"
  # O retry pode estar em espera de até 60 s (max_interval) quando a rede volta.
  queued="$(await_event "$queued_id" 150)"
  sleep 10
  queued="$(graylog_api -G "${GRAYLOG_URL}/api/search/universal/relative" --data-urlencode "query=otel_attributes_session_id:\"$queued_id\"" \
    --data-urlencode range=900 --data-urlencode limit=5 --data-urlencode 'fields=timestamp')"
  check "evento da fila entregue uma vez só depois do reinício" "$(jqd '.total_results == 1' <<<"$queued")"
  check "evento da fila com o horário original (não o da entrega)" \
    "$(jqd --argjson t "$past_s" '(.messages[0].message.timestamp // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $g | ($g - $t | fabs) <= 1' <<<"$queued")"
fi

if [[ "$failures" -gt 0 ]]; then
  echo "${failures} verificação(ões) falharam (run ${run_id})."
  exit 1
fi
echo "Smoke da telemetria OK (run ${run_id})."
