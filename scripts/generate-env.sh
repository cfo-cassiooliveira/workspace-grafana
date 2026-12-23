#!/usr/bin/env bash
# Gera o .env local com segredos aleatórios (nunca versionado). Não sobrescreve um .env existente.
# Uso: ./scripts/generate-env.sh   (informa onde está a senha do break-glass, sem imprimi-la)
set -euo pipefail

cd "$(dirname "$0")/.."

# Lê uma variável do .env de um projeto vizinho sem exibir o valor (nem no argv). Vazio se ainda não existir.
read_sibling_secret() {
  local file="$1" name="$2"
  [[ -f "$file" ]] || return 0
  { grep -m1 "^${name}=" "$file" || true; } | cut -d= -f2- | tr -d '\r'
}

# Segredos copiados de projetos vizinhos: variável|arquivo de origem|comentário gravado no .env.
COPIED_SECRETS=(
  'KC_GRAFANA_CLIENT_SECRET|../keycloak/.env|Segredo do client "grafana" do Keycloak (copiado de ../keycloak/.env).'
  'OTEL_INPUT_TOKEN|../graylog/.env|Token do input OpenTelemetry do Graylog, usado pelo Collector da telemetria do Claude Code (copiado de ../graylog/.env).'
)

# Acrescenta ao .env cada segredo copiado que ainda falta; avisa quando a origem também não o tem.
append_copied_secrets() {
  local entry name file comment secret
  for entry in "${COPIED_SECRETS[@]}"; do
    IFS='|' read -r name file comment <<<"$entry"
    grep -q "^${name}=." .env && continue
    secret="$(read_sibling_secret "$file" "$name")"
    if [[ -n "$secret" ]]; then
      printf '# %s\n%s=%s\n' "$comment" "$name" "$secret" >> .env
      echo "${name} copiado de ${file} (valor não exibido)."
    else
      echo "AVISO: ${file} não tem ${name}; rode o generate-env.sh de lá e depois este de novo."
    fi
  done
}

if [[ -f .env ]]; then
  # Não sobrescreve o .env, mas completa os segredos copiados que ainda faltarem (ex.: .env anterior ao T06 ou à spec 002).
  echo ".env já existe; os segredos gerados não foram alterados (apague-o para gerar novos)."
  append_copied_secrets
  exit 0
fi

# Aleatório alfanumérico de tamanho fixo (base64 pode render menos que o pedido: gera de sobra).
random() { openssl rand -base64 96 | tr -dc 'A-Za-z0-9' | head -c "$1"; }

# Usuário do break-glass com sufixo aleatório: nunca "admin" (Art. IV; ADR-0002 item 4).
admin_user="bg-$(openssl rand -hex 3)"

umask 077
cat > .env <<ENVFILE
# Gerado por scripts/generate-env.sh em $(date -u +%Y-%m-%dT%H:%M:%SZ). NUNCA versione este arquivo.
# Conta local de recuperação (break-glass), usada só se o Keycloak estiver fora do ar.
GRAFANA_ADMIN_USER=${admin_user}
GRAFANA_ADMIN_PASSWORD=$(random 32)
# Chave de assinatura/cifra de segredos do Grafana (datasources, sessões). Trocá-la invalida segredos salvos.
GF_SECURITY_SECRET_KEY=$(random 48)
ENVFILE
append_copied_secrets
chmod 600 .env

echo ".env criado (0600). Usuário break-glass e senha: GRAFANA_ADMIN_USER / GRAFANA_ADMIN_PASSWORD no .env."
