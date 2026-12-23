# ADR-0006: Telemetria do Claude Code com OpenTelemetry Collector e Tempo na stack local

- **Status**: Proposto
- **Data**: 2026-12-22
- **Decisores**: Cassio de Oliveira
- **Artigos da Constituição relacionados**: Art. II.1, Art. IV.4, Art. IV.6, Art. VI, Art. VII.1

## Contexto

O Claude Code exporta métricas, eventos (logs) e traces em OpenTelemetry, mas nenhum desses dados é coletado hoje. A stack
local já tem Prometheus (métricas, ADR-0003), Graylog (logs) e Grafana. Faltam três coisas: um destino para traces, porque
nem o Prometheus nem o Graylog guardam traces; um ponto que apague conteúdo sensível antes de gravar, já que com
`OTEL_LOG_TOOL_DETAILS=1` os dados passam a trazer comandos, caminhos e argumentos, e o login pela conta claude.ai inclui o
`user.email`; e tolerância ao Graylog desligado, já que o Claude Code é usado todos os dias e a stack de logs nem sempre
está de pé. O input OpenTelemetry do Graylog 7.2 aceita só logs e só por gRPC. Decisões do Cassio em 22/12/2026: stack
local, traces beta ligados, nomes reais de skills e subagentes com o conteúdo apagado, coleta sempre ligada com fila em disco.

## Decisão

1. Um **OpenTelemetry Collector** (distribuição contrib 0.167.0, imagem com tag e digest) recebe os três sinais por
   OTLP/HTTP só em `127.0.0.1:4318`, deixa passar só os atributos de uma lista de permitidos (processor `redaction`,
   *fail-closed*; plan da spec 002, seção 5) e roteia: métricas para o Prometheus (scrape), eventos para o Graylog
   (OTLP/gRPC com TLS 1.3 e bearer token; o certificado vem de uma CA local gerada pelo `generate-env.sh` do graylog,
   porque a extensão `bearertokenauth` não envia token por canal aberto) e traces para o Tempo. O que dá para cortar na origem é cortado por variável no
   Claude Code (ids de conta), e as métricas vêm acumuladas (`cumulative`).
2. **Grafana Tempo** 3.1.2 em modo monolítico, com armazenamento local e `block_retention: 720h`, é o backend de traces.
3. Os exportadores para Graylog e Tempo usam **fila persistente em disco** (`file_storage`) com limite de tamanho.
4. Collector e Tempo ficam num projeto compose próprio (`grafana-telemetry`) no `workspace-grafana`, sempre ligados; o
   Prometheus e o Grafana entram nas redes da telemetria por overrides, como no ADR-0005.
5. Os totais da revisão semanal vêm dos eventos no Graylog; custo e tokens por skill e por subagente vêm das métricas,
   porque só elas carregam essa atribuição. O Graylog grava `cost_usd` como `double` e tokens e `duration_ms` como `long`
   (tipos fixos no index set, para as somas não dependerem do primeiro documento).
6. Collector e Tempo registram em `json-file` com rotação, sem GELF: a stack sempre ligada não pode depender do Graylog.
   As métricas internas do Collector (fila, entregas, perdas) entram no dashboard.
7. Sem ACL na pasta do dashboard (ver Consequências).

## Alternativas consideradas

| Alternativa | Prós | Contras | Motivo da rejeição |
|---|---|---|---|
| Claude Code direto aos backends, sem Collector (métricas pelo exporter `prometheus`, logs direto ao Graylog) | Um componente a menos | Sem ponto para apagar atributos; sem fila; o Graylog não aceita HTTP; métricas só existem enquanto a sessão está aberta | Não cumpre RN-02/RN-03 nem a coleta contínua |
| Jaeger para traces | Interface própria madura | Fora do Grafana; um segundo lugar para olhar | O Tempo é datasource nativo do Grafana e tem retenção por tempo simples |
| Grafana Cloud | Sem infraestrutura local | Dados de uso fora da máquina; limites do plano gratuito | Decisão do Cassio: stack local por enquanto |
| Lista de atributos a apagar (em vez de lista de permitidos) | Atributo útil novo passa sem mudança | Atributo sensível novo também passa, em silêncio | Privacidade deve falhar fechada (LGPD, Art. IV.6) |
| Só métricas e eventos, sem traces | Menos volume | Sem visão de onde cada tarefa gasta tempo | Decisão do Cassio: ligar o beta e revisar em ~2 semanas |

## Consequências

- **Positivas**: os três sinais na mesma stack e no mesmo Grafana; privacidade aplicada num único ponto testável; eventos
  não se perdem com o Graylog desligado; desligar os traces não afeta o resto.
- **Negativas / riscos**: dois containers sempre ligados (~300 MB); o Collector depende da rede `observability` existir;
  nomes de atributos do beta podem mudar (a lista de permitidos descarta o que for novo, e o smoke acusa campo renomeado);
  um processo local pode enviar telemetria falsa (aceito: loopback, um usuário); a CA local e o token precisam ser
  rotacionados juntos (procedimento no README do graylog). **Risco residual aceito**: no Grafana OSS qualquer usuário do
  Grafana, inclusive `grafana-viewer`, consulta qualquer datasource por `/api/ds/query` (ADR-0001/0004), então esconder a
  pasta não protegeria nada. Ele veria uso agregado (modelo, custo, tokens, nomes de ferramenta, skill e subagente), nunca
  conteúdo ou identidade, que o Collector não deixa gravar. **Risco aceito com prazo**: o Tempo 3.1.2 (última versão em
  22/12/2026) tem 8 CVEs HIGH em bibliotecas Go já corrigidas no upstream (Trivy `image`, entre elas GHSA-vf52-ppm4-c35w
  e CVE-2026-97044, negação de serviço). Mitigação: o Tempo só é alcançável pelas redes `internal` `traces` e
  `telemetry-metrics` (Collector, Grafana e Prometheus), sem porta no host. Atualizar quando sair a próxima versão e
  rodar o Trivy `image` de novo; revisão até 2027-01-31.
- **Ações decorrentes**: tarefas T01–T10 da spec 002; input, index set e stream no repositório `graylog`; bloco `env` no
  `claude-config`; revisão do volume de traces ~2 semanas após a aplicação.
