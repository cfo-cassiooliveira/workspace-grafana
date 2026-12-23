# Spec 002 — Telemetria do Claude Code na stack local

- **Status**: Em revisão
- **Data**: 2026-12-22 · **Autor**: Cassio de Oliveira (planejamento com Claude Code)
- **Projeto/Bounded context**: workspace-grafana (com mudanças em `graylog` e `claude-config`)

## 1. Problema e objetivo

O Claude Code é a ferramenta de trabalho diária do Cassio, mas hoje não há nenhum dado sobre como ele é usado: quanto
consome do limite do plano, quais tarefas demoram, quais ferramentas falham e quanto cada skill ou subagente custa. Sem
isso, mudanças na configuração (skills, subagentes, hooks, o pacote "turbinar") são avaliadas só por impressão.

O Claude Code exporta métricas, eventos e traces em OpenTelemetry. O objetivo é receber esses dados na stack de
observabilidade que já existe (Prometheus, Graylog e Grafana), acrescentando só o que falta para traces, e ter um
dashboard pronto para uma **revisão semanal rápida**.

**Métricas de sucesso**
- Revisão semanal feita em até 5 minutos, só olhando o dashboard.
- 100% das sessões do Claude Code da semana aparecem nos totais (nenhum dia sem dados com o Collector de pé).
- Zero ocorrências de texto de prompt, e-mail, comando ou caminho de arquivo nos dados gravados (verificado por teste).
- Em ~2 semanas de uso, decisão registrada sobre manter ou desligar os traces beta, com base no volume medido.

## 2. Usuários e permissões

| Perfil | O que pode fazer nesta feature |
|---|---|
| Cassio (role `admin` ou `grafana-editor` no Keycloak) | Ver o dashboard e explorar os traces no Grafana |
| `grafana-viewer` | Pode consultar os datasources pela API do Grafana (limite do Grafana OSS, ADR-0001/0004); os dados não têm conteúdo nem identidade |
| Processos locais da máquina | Enviar telemetria ao Collector (só pela interface de loopback) |
| Qualquer origem fora da máquina | Nada: o Collector não é alcançável pela rede |

## 3. Histórias de usuário e critérios de aceite

### US-01 — Coleta contínua sem perder eventos
**Como** Cassio, **quero** que a telemetria seja coletada sempre que eu uso o Claude Code, **para** que a revisão semanal
cubra a semana inteira, mesmo nos dias em que o Graylog ou o Prometheus ficam desligados.

```gherkin
Cenário: coleta com toda a stack de pé
  Dado o Collector, o Tempo, o Graylog e o Prometheus de pé
  Quando uso o Claude Code com a configuração de telemetria aplicada
  Então em até 1 minuto os eventos aparecem no Graylog, as métricas no Prometheus e os traces no Tempo

Cenário: Graylog desligado durante o uso
  Dado o Collector de pé e o Graylog desligado
  Quando uso o Claude Code
  Então os eventos ficam na fila em disco do Collector
  E quando o Graylog volta, os eventos são entregues sem duplicar e com o horário original

Cenário: Collector reiniciado com eventos na fila
  Dado eventos ainda não entregues na fila em disco
  Quando o Collector reinicia
  Então os eventos continuam na fila e são entregues depois

Cenário: Collector desligado
  Dado o Collector desligado
  Quando uso o Claude Code
  Então o Claude Code funciona normalmente, sem erro nem lentidão perceptível
  E os dados desse período não são coletados (limite aceito)
```

### US-02 — Privacidade dos dados coletados
**Como** Cassio, **quero** que nenhum conteúdo das minhas conversas e nenhum dado pessoal seja gravado, **para** cumprir a
LGPD e a Constituição (Art. IV.6) mesmo com os nomes de skills e subagentes visíveis.

```gherkin
Cenário: conteúdo removido antes de gravar
  Dado um evento, um span ou uma métrica com texto de prompt, e-mail, identificadores de conta, comando do Bash,
    argumentos de ferramenta, caminho de arquivo ou mensagem de erro completa
  Quando passa pelo Collector
  Então nenhum desses atributos chega ao Graylog, ao Tempo ou ao Prometheus
  E os nomes de ferramenta, skill, subagente, servidor MCP e o tipo de erro continuam presentes

Cenário: atributo desconhecido
  Dado um evento ou span com um atributo que não está na lista de permitidos
  Quando passa pelo Collector
  Então o atributo é descartado

Cenário: configuração do Claude Code não pede texto de prompt
  Dado o bloco de variáveis versionado no claude-config
  Então ele não liga a coleta de texto de prompt nem de corpo bruto das chamadas à API
```

### US-03 — Revisão semanal
**Como** Cassio, **quero** um dashboard com os recortes da revisão semanal, **para** acompanhar o consumo do limite do
plano e achar o que melhorar na configuração.

```gherkin
Cenário: abrir o dashboard da semana
  Dado dados de pelo menos uma sessão nos últimos 7 dias
  Quando abro "Claude Code - Revisão semanal"
  Então vejo, para os últimos 7 dias: tokens por tipo e por modelo, custo estimado, custo e tokens por skill e por
    subagente, as 10 tarefas mais demoradas, as ferramentas mais lentas, os erros de ferramenta por ferramenta e tipo,
    os erros de API, a média de spans por dia, a fila e as perdas da coleta

Cenário: semana sem uso
  Dado nenhum dado nos últimos 7 dias
  Quando abro o dashboard
  Então os painéis mostram "Sem dados no período" em vez de erro

Cenário: Tempo fora do ar
  Dado o Tempo desligado
  Quando abro o dashboard
  Então só o painel de tarefas mais demoradas indica falha da fonte de dados; os demais continuam funcionando
```

### US-04 — Retenção limitada
**Como** Cassio, **quero** que os dados expirem sozinhos, **para** não encher o disco em silêncio.

```gherkin
Cenário: retenção de 30 dias
  Dado dados com mais de 30 dias
  Então eles são apagados do Tempo, do Prometheus e do Graylog (Graylog: de 30 a 35 dias, como os demais index sets)

Cenário: fila em disco limitada
  Dado o Graylog desligado por muito tempo
  Quando a fila em disco atinge o limite de tamanho
  Então o Collector descarta os eventos mais novos que não cabem e registra o descarte no próprio log, sem travar
```

### US-05 — Desligar os traces beta sem perder o resto
**Como** Cassio, **quero** poder desligar os traces, **para** reverter o beta se o volume não compensar.

```gherkin
Cenário: traces desligados
  Dado a variável de traces beta removida da configuração do Claude Code
  Quando uso o Claude Code
  Então métricas e eventos continuam chegando e só o painel de tarefas mais demoradas fica vazio
```

### US-06 — Preparado, mas não aplicado
**Como** Cassio, **quero** que tudo fique preparado e versionado sem ser aplicado na máquina, **para** aplicar junto com o
pacote "turbinar" quando eu fechar as decisões pendentes dele.

```gherkin
Cenário: preparação concluída
  Dado as tarefas desta spec concluídas
  Então o código está em branches DEV-NNN dos três repositórios, com testes e CI verdes
  E nada foi instalado em ~/.claude nem mesclado na master

Cenário: aplicação
  Dado o pacote "turbinar" liberado pelo Cassio
  Quando a aplicação é feita
  Então segue o roteiro de aplicação do plano e termina com o smoke de telemetria verde
```

## 4. Regras de negócio

| ID | Regra |
|---|---|
| RN-01 | Texto de prompt nunca é coletado: `OTEL_LOG_USER_PROMPTS` e `OTEL_LOG_RAW_API_BODIES` ficam desligados, e o Collector apaga `prompt`, `prompt_text` e `user_prompt` como segunda barreira. |
| RN-02 | Nomes de skills, subagentes e MCP aparecem com os valores reais (`OTEL_LOG_TOOL_DETAILS=1`). O Collector só deixa passar os atributos de uma **lista de permitidos** (plano, seção 5): o conteúdo que essa opção acrescenta, e qualquer atributo novo de versões futuras, é descartado até ser aprovado. |
| RN-03 | Identificadores pessoais e de conta não são gravados: os ids de conta são desligados na origem (`OTEL_METRICS_INCLUDE_ACCOUNT_UUID=false`) e o e-mail, que não tem como ser desligado, fica fora da lista de permitidos. `session.id` fica só nos eventos e nos traces, onde agrupa as tarefas; nas métricas ele sairia como uma série nova por sessão. |
| RN-04 | Retenção de 30 dias em todos os destinos; a fila em disco do Collector tem limite de tamanho. |
| RN-05 | O Collector só aceita conexões pela interface de loopback do host. |
| RN-06 | O custo exibido é o custo **estimado** que o Claude Code calcula; no plano por assinatura ele não é cobrança e serve só como medida relativa de consumo. O dashboard diz isso na descrição do painel. |
| RN-07 | Configuração só por arquivo, como o resto do projeto: nada criado só pela UI do Grafana ou do Graylog. |

## 5. Requisitos não funcionais

- Desempenho: a telemetria não pode deixar o Claude Code perceptivelmente mais lento; a exportação é assíncrona e em lote.
- Memória: Collector + Tempo somados em até ~300 MB (`mem_limit`), porque ficam sempre ligados.
- Disponibilidade: Collector e Tempo com `restart: unless-stopped`; os eventos toleram o Graylog desligado (fila em disco).
- Dados pessoais (LGPD): nenhum dado pessoal é gravado (RN-01 a RN-03); retenção de 30 dias; uso pessoal, sem
  compartilhamento.
- Segurança: imagens fixadas por tag e digest; containers sem root, com `read_only`, `cap_drop: [ALL]` e
  `no-new-privileges`; segredo do input do Graylog só no `.env`.
- Auditoria: a revisão de volume dos traces (~2 semanas) fica registrada no `summary.md` desta spec.

## 6. Fora de escopo

- Grafana Cloud (a conta existe, mas fica fora por enquanto).
- Alertas sobre consumo ou custo; o uso previsto é a revisão semanal.
- Evals e o Stop hook de build e teste (item 08): entram no pacote "turbinar", não nesta spec.
- Lembrete da revisão semanal: fica com o Muse, junto da revisão de domingo.
- Telemetria de outros clientes (Claude Desktop, sessões na nuvem).

## 7. Premissas e dúvidas em aberto

- [Premissa] Decisões do Cassio em 22/12/2026: stack local; traces beta ligados; texto de prompt fora; nomes reais com
  conteúdo apagado no Collector; Collector e Tempo sempre ligados com fila em disco; aplicação só com o "turbinar" fechado.
- [Premissa] Collector e Tempo ficam no `workspace-grafana`, em um projeto compose próprio (o Tempo é fonte de dados do
  Grafana e segue as mesmas regras de imagem e hardening).
- [Premissa] Os totais da semana vêm dos eventos do Graylog, que passam pela fila em disco; o Prometheus guarda as séries
  de acompanhamento e pode ter lacunas quando a stack de métricas estiver desligada.
- [Decisão de implementação] Sem ACL na pasta do dashboard: no Grafana OSS qualquer usuário consulta qualquer datasource
  por `/api/ds/query`, então esconder a pasta não protegeria os dados. A proteção real é a lista de permitidos do Collector
  (sem conteúdo nem identidade). Risco residual registrado no ADR-0006.
- [Decisão de implementação] Custo e tokens por skill e por subagente vêm das métricas (Prometheus): os eventos `api_request`
  não carregam skill nem subagente (confirmado na T07).
- [Decisão de implementação] O input OpenTelemetry do Graylog exige TLS (CA local gerada pelo `generate-env.sh` do graylog)
  porque o token de acesso só trafega em canal cifrado.
- [Resolvida na T07] Nomes reais dos campos no Graylog 7.2 (`otel_attributes_*`, `otel_resource_attributes_*`) e dos spans
  e métricas do Claude Code: ver `docs/reference.md`, "Telemetria do Claude Code".
