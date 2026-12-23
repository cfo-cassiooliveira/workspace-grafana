#!/usr/bin/env bash
# Teste estático da telemetria do Claude Code (spec 002, ADR-0006): Collector (lista de permitidos fail-closed, ordem dos
# processors, fila em disco, TLS até o Graylog), Tempo (retenção de 30 dias) e compose (digests, só 127.0.0.1:4318,
# endurecimento, redes internas). Roda sem stack de pé; o comportamento em execução é provado pelo smoke-telemetry.sh.
# Uso: ./tests/telemetry/telemetry-config.test.sh   (exige Docker para yq/jq pinados, ou yq e jq locais)
# shellcheck disable=SC2016  # "$" nas expressões do jq é variável do jq, não do shell.
set -euo pipefail

cd "$(dirname "$0")/../.."
JQ_IMAGE="ghcr.io/jqlang/jq@sha256:096b83865ad59b5b02841f103f83f45c51318394331bf1995e187ea3be937432"
# yq (MIT) só converte YAML em JSON; as asserções são em jq.
YQ_IMAGE="mikefarah/yq:4.55.1@sha256:fa87b3ad7c976c0bed64906caf15d7038da29b47d70259a613aa7694de6dc71b"
COLLECTOR_IMAGE="otel/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0"
COLLECTOR="telemetry/otel-collector.yaml"
TEMPO="telemetry/tempo.yaml"
COMPOSE="docker-compose.telemetry.yml"
fail=0
ok() { echo "OK   $*"; }
bad() { echo "FALHA $*"; fail=1; }
# check "descrição" "expressão jq" json: OK se a expressão der true.
check() { if [[ "$(jqs -r "$2" <<<"$3")" == "true" ]]; then ok "$1"; else bad "$1"; fi; }

jqs() { if command -v jq >/dev/null 2>&1; then jq "$@"; else docker run -i --rm "$JQ_IMAGE" "$@"; fi; }
to_json() { if command -v yq >/dev/null 2>&1; then yq -o=json '.' "$1"; else docker run -i --rm "$YQ_IMAGE" -o=json '.' < "$1"; fi; }

collector="$(to_json "$COLLECTOR")"
tempo="$(to_json "$TEMPO")"
compose="$(to_json "$COMPOSE")"

echo "== Collector: entrada e privacidade"
check "entrada só OTLP/HTTP em :4318 (sem gRPC)" \
  '.receivers | keys == ["otlp"] and (.otlp.protocols | keys == ["http"]) and .otlp.protocols.http.endpoint == "0.0.0.0:4318"' "$collector"
check "redaction fail-closed: allow_all_keys false e summary silent" \
  '.processors["redaction/allowlist"] | .allow_all_keys == false and .summary == "silent"' "$collector"
check "lista de permitidos sem chaves repetidas" \
  '.processors["redaction/allowlist"].allowed_keys | length > 50 and length == (unique | length)' "$collector"
# Conteúdo e dados pessoais documentados pelo Claude Code (RN-01 a RN-03). Nenhum pode entrar na lista de permitidos.
forbidden='["prompt","prompt_text","user_prompt","response","error","tool_parameters","tool_input","file_path",
  "full_command","bash_command","new_context","system_reminders","system_prompt_preview","user_system_prompt",
  "response.model_output","content","output","diff","body","body_ref","hook_definitions","hook_matcher","server_name",
  "classifier_category","client.platform","host.name","host.id","workspace.host_paths"]'
check "nenhuma chave de conteúdo (prompt, comando, caminho, argumentos, mensagem de erro, host) permitida" \
  "(.processors[\"redaction/allowlist\"].allowed_keys) as \$a | ${forbidden//$'\n'/} | map(select(. as \$f | \$a | index(\$f))) == []" "$collector"
check "nenhuma chave de identidade (user.*, organization.*, vcs.*, managed_settings.*, ccr.*) permitida" \
  '[.processors["redaction/allowlist"].allowed_keys[] | select(test("^(user|organization|vcs|managed_settings|ccr)\\."))] == []' "$collector"
check "toda pipeline começa por memory_limiter seguido da lista de permitidos" \
  '[.service.pipelines[] | .processors[0:2] == ["memory_limiter", "redaction/allowlist"]] | length == 3 and all' "$collector"
check "session.id sai das métricas (transform na pipeline de métricas)" \
  '(.service.pipelines.metrics.processors | index("transform/metrics_without_session") != null)
   and (.processors["transform/metrics_without_session"].metric_statements[0].statements | index("delete_key(datapoint.attributes, \"session.id\")") != null)' "$collector"

echo "== Collector: destinos"
check "logs -> Graylog, traces -> Tempo, métricas -> Prometheus" \
  '.service.pipelines | .logs.exporters == ["otlp_grpc/graylog"] and .traces.exporters == ["otlp_grpc/tempo"] and .metrics.exporters == ["prometheus"]' "$collector"
check "Graylog com TLS (CA local, TLS 1.3) e bearer token do ambiente" \
  '.exporters["otlp_grpc/graylog"] as $g | ($g.tls.insecure // false) == false and $g.tls.ca_file == "/etc/otelcol-contrib/graylog-ca.pem"
   and $g.tls.min_version == "1.3" and $g.auth.authenticator == "bearertokenauth/graylog"
   and .extensions["bearertokenauth/graylog"].token == "${env:OTEL_INPUT_TOKEN}"' "$collector"
check "Graylog e Tempo com fila persistente limitada e retry sem prazo" \
  '[.exporters["otlp_grpc/graylog"], .exporters["otlp_grpc/tempo"]] | map(.sending_queue.enabled == true
   and .sending_queue.storage == "file_storage/queue" and .sending_queue.sizer == "items" and .sending_queue.queue_size > 0
   and .retry_on_failure.enabled == true and .retry_on_failure.max_elapsed_time == "0s") | all' "$collector"
check "fila em disco no volume do compose (/var/lib/otelcol/queue)" \
  '.extensions["file_storage/queue"].directory == "/var/lib/otelcol/queue" and (.service.extensions | index("file_storage/queue") != null)' "$collector"
check "Prometheus: contadores guardados 8 dias e sem timestamps" \
  '.exporters.prometheus | .endpoint == "0.0.0.0:8889" and .metric_expiration == "192h" and (.send_timestamps // false) == false' "$collector"
check "métricas internas do Collector com sufixo _total (convenção do Prometheus)" \
  '.service.telemetry.metrics.readers[0].pull.exporter.prometheus | .port == 8888 and .without_type_suffix == false' "$collector"

echo "== Tempo"
check "retenção de 720h no backend_scheduler e no backend_worker" \
  '.backend_scheduler.provider.compaction.compaction.block_retention == "720h" and .backend_worker.compaction.block_retention == "720h"' "$tempo"
check "sem relatório de uso e sem gerador de métricas" '.usage_report.reporting_enabled == false and (has("metrics_generator") | not)' "$tempo"
check "recebe só OTLP/gRPC (do Collector)" '.distributor.receivers | keys == ["otlp"] and (.otlp.protocols | keys == ["grpc"])' "$tempo"

echo "== Compose"
check "toda imagem fixada por tag + digest" \
  '[.services[].image] | map(test("^[^@ ]+:[^@ ]+@sha256:[0-9a-f]{64}$")) | all' "$compose"
check "única porta publicada: 127.0.0.1:4318 do Collector" \
  '[.services | to_entries[] | select(.value.ports) | {(.key): .value.ports}] == [{"otel-collector": ["127.0.0.1:4318:4318"]}]' "$compose"
check "serviços endurecidos (usuário não root, read_only, cap_drop ALL, no-new-privileges, mem_limit)" \
  '[.services["otel-collector"], .services.tempo] | map(.user == "10001:10001" and .read_only == true and .cap_drop == ["ALL"]
   and (.security_opt | index("no-new-privileges:true") != null) and (.mem_limit != null) and .restart == "unless-stopped") | all' "$compose"
check "log local com rotação no Collector e no Tempo (sempre ligados)" \
  '[.services["otel-collector"], .services.tempo] | map(.logging == {"driver": "json-file", "options": {"max-size": "10m", "max-file": "3"}}) | all' "$compose"
check "volume-init sem rede e só com CHOWN/FOWNER" \
  '.services["volume-init"] | .network_mode == "none" and .cap_drop == ["ALL"] and .cap_add == ["CHOWN", "FOWNER"] and .read_only == true' "$compose"
check "redes traces e telemetry-metrics internas; observability externa" \
  '.networks | .traces.internal == true and .["telemetry-metrics"].internal == true and .observability.external == true' "$compose"
check "Tempo fora da observability e da rede de entrada" \
  '.services.tempo.networks | (index("observability") == null) and (index("ingest") == null)' "$compose"
check "token só pelo .env, com erro claro quando falta" \
  '.services["otel-collector"].environment.OTEL_INPUT_TOKEN | startswith("${OTEL_INPUT_TOKEN:?")' "$compose"
check "CA do Graylog montada só para leitura, sem criar caminho ausente" \
  '[.services["otel-collector"].volumes[] | objects | select(.target == "/etc/otelcol-contrib/graylog-ca.pem")]
   | length == 1 and .[0].read_only == true and .[0].bind.create_host_path == false' "$compose"

echo "== Prometheus"
prometheus="$(to_json prometheus/prometheus.yml)"
override="$(to_json prometheus/docker-compose.claude.yml)"
check "jobs claude-code (:8889), otel-collector (:8888) e tempo (:3200)" \
  '[.scrape_configs[] | select(.static_configs[0].labels.project == "claude-code") | {(.job_name): .static_configs[0].targets}] | add
   == {"claude-code": ["otel-collector:8889"], "otel-collector": ["otel-collector:8888"], "tempo": ["tempo:3200"]}' "$prometheus"
check "override só põe o Prometheus na rede externa telemetry-metrics" \
  '(.services | keys == ["prometheus"]) and .services.prometheus.networks == {"telemetry-metrics": {}}
   and .networks["telemetry-metrics"] == {"name": "telemetry-metrics", "external": true}' "$override"

echo "== Grafana"
tempo_ds="$(to_json provisioning/datasources/tempo.yaml)"
traces_override="$(to_json docker-compose.traces.yml)"
check "datasource Tempo (uid tempo) pela rede interna, não editável e sem credencial" \
  '.datasources | length == 1 and (.[0] | .uid == "tempo" and .type == "tempo" and .url == "http://tempo:3200"
   and .editable == false and (has("basicAuth") | not) and (has("secureJsonData") | not))' "$tempo_ds"
check "override só põe o Grafana na rede externa traces" \
  '(.services | keys == ["grafana"]) and .services.grafana.networks == {"traces": {}}
   and .networks.traces == {"name": "traces", "external": true}' "$traces_override"

# O próprio Collector valida a configuração (chaves, tipos e componentes da versão fixada). A CA só é lida ao iniciar.
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  if MSYS_NO_PATHCONV=1 docker run --rm --tmpfs /var/lib/otelcol/queue:uid=10001,gid=10001 -e OTEL_INPUT_TOKEN=x \
      -v "$(pwd -W 2>/dev/null || pwd)/${COLLECTOR}:/etc/otelcol-contrib/config.yaml:ro" "$COLLECTOR_IMAGE" \
      validate --config /etc/otelcol-contrib/config.yaml >/dev/null 2>&1; then
    ok "otelcol validate (0.167.0) aceita a configuração"
  else
    bad "otelcol validate (0.167.0) recusou a configuração"
  fi
else
  echo "AVISO otelcol validate não rodou (sem Docker)."
fi

if [[ $fail -ne 0 ]]; then echo "telemetria: REPROVADO"; exit 1; fi
echo "telemetria: APROVADO"
