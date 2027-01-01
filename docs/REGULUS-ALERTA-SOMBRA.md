# Regulus: sentinela independente em sombra (t_018b0b31)

**track: platform · sem publicação.** Componente de teste finito, não um cron, serviço, substituto do Alertmanager ou autorização de rollout. O warning inicial **não** antecedeu o incidente. Nenhuma regra, ponte, porta, configuração de host ou credencial foi alterada.

## Rotas e semântica

Em Mercúrio, fora do K3s:

- Host → SSH privado existente da VCN, host key já confiável, leitura sem sudo de `/proc/meminfo`, `/proc/pressure/{io,memory}` e `/proc/vmstat`. O coletor converte `kB` do kernel para bytes (×1024); limiares são **decimais**. Warning: `<1.500.000.000` e I/O `some` ≥20% em uma janela móvel de 120 s, por ≥60 s observados. Fração: delta do contador /120; interpolação só no limite esquerdo dentro de cadência válida; um buraco >35 s, falta de amostra ou reset invalida a janela. Crítico: `<800.000.000` por ≥60 s, independente de I/O; isso é gravidade, não previsão.
- API → `/readyz` direto na VCN com TLS e kubeconfig existentes, sem proxy de Service; 2 perdas/timeout/resposta `unready` consecutivos. Erro de auth ou sonda inválida não vira impacto de API. Cloudflare → GET HTTPS existente do Bifrost, sem seguir redirects; 526 é sinal separado, com 2xx/3xx para recuperação. Um 200 no ingress não apaga falha privada; perda do transporte/sonda não é 526. A API é **alvo**, não fonte exigida para gerar/entregar eventos.
- Duas coletas inválidas consecutivas → `no_data`; não converte em zero nem resolve pressão já disparada. Reinicia o `for` pendente. PSI de memória `some/full` e `workingset_refault_{anon,file}` acompanham as transições como contadores de diagnóstico, não como gates. Falha da própria sonda também tem estado separado.
- Um envelope por transição/tick, chave `regulus/availability`, sinais ativos preservados; entradas repetidas não repetem evento. `NodeSystemSaturation` e `KubeAPIErrorBudgetBurn`, quando correlacionados à mesma Regulus e janela pelo roteador, entram só como contexto; não abrem alerta de sombra separado e nunca silenciam impacto. O coletor não consulta a ponte nem finge ter visto os alertas dela. A deduplicação **entre** destinos (Kanban/Telegram legado) requer integração futura revisada; o piloto só emite NDJSON, não faz mutação da ponte/regras.

## Reproduzir

```sh
python3 -B -m unittest discover -s tests -p test_regulus_shadow.py -v
bash scripts/test-alert-rules.sh
# Consultar apenas via acesso já autorizado:
kubectl --kubeconfig "$HOME/.kube/k3s-oci.yaml" --request-timeout=15s get --raw \
 '/api/v1/namespaces/monitoring/services/vmsingle-vmks:8428/proxy/api/v1/export?match%5B%5D=%7B__name__%3D~%22node_memory_MemAvailable_bytes%7Cnode_pressure_io_waiting_seconds_total%7Cnode_pressure_memory_waiting_seconds_total%7Cnode_pressure_memory_stalled_seconds_total%7Cnode_vmstat_workingset_refault_.*%22%2Cinstance%3D%2210.20.1.108%3A9100%22%7D&start=2026-12-31T00%3A46%3A00Z&end=2027-01-01T01%3A20%3A00Z' > vm-raw.ndjson
python3 scripts/regulus-shadow.py replay vm-raw.ndjson \
  --start "$(date -ud '2027-01-01 00:35' +%s)" --end "$(date -ud '2027-01-01 01:20' +%s)"
python3 scripts/regulus-shadow.py replay vm-raw.ndjson \
  --start "$(date -ud '2026-12-31 00:46' +%s)" --end "$(date -ud '2027-01-01 00:46' +%s)"
# Só em Mercúrio, coleta limitada, sem publicar/instalar:
python3 scripts/regulus-shadow.py live --count 1
strace -f -qq -s 0 -e trace=connect -o drill.connect \
  python3 scripts/regulus-shadow.py live --count 2 --drill-readyz-timeout
```

## Resultado 2027-01-01 UTC

- Dados brutos (`/api/v1/export`, sem preencher com lookback): 2.948 timestamps separados por **30.000 ms**. Baseline contínua de 24 h, 2.880 amostras, sem lacuna; janela do incidente 00:35–01:20, 90 amostras, sem lacuna. A série de refaults não existia nesse histórico, mas a coleta SSH real retornou os dois contadores. Não use o scrape como histórico de disponibilidade de `readyz` ou do ingress.
- Primeiro impacto verificável: `watch.log` de t_72720ade, linha 67: **sonda API privada iniciada 00:51:26Z**, duas operações com TLS handshake timeout no mesmo lote (linha 66 verde às 00:51:11Z, linha 68 novamente verde às 00:51:58Z). Não era uma sonda dedicada a `readyz`; esse histórico não existe. Primeiro 526 observável do ai-memory no lote iniciado às **00:56:44Z** e registrado até **00:57:47Z** (sessão de t_72720ade, saída 10956); seguinte confirma Bifrost e ai-memory (10958). Não equiparar esses marcos nem usar a hora do comentário tardio como onset.
- Regra inicial: primeira satisfação **01:00:29.919Z**, I/O de 99,85% e MemAvailable 1.460.232.192 bytes. **9m03.919s após o início da primeira sonda API que falhou**; também depois do primeiro 526 comprovado. Foram 2 firings no incidente, zero na baseline. Crítico não disparou (mínimo **1.187.139.584 bytes**); logo não é prevenção nesse caso.

| Calibração (mesmos 120 s + 60 s) | Primeiro warning UTC | Firings na baseline/24 h | Uso |
|---|---:|---:|---|
| 1,5 GB / 20% | 01:00:29.919 | 0 | referência tardia |
| 1,7 GB / 20% | 00:52:29.919 | 0 | tardia para API; antes do 526 observado, não do início real do impacto |
| 1,7 GB / 7,5% | 00:51:59.919 | 0 | testar em sombra, ainda tardia para API |
| 2,2 GB / 10% | 00:42:29.919 | 9 | rejeitar como página: antecipa, mas custa ruído |
| 2,4 GB / 20% | 00:52:29.919 | 1 | tardia e mais ruído |

- Controle real: SSH trouxe memória, PSI e refaults; `/readyz` retornou `ok`, ingress 200. Drill: substituiu a chamada de `readyz` por um subprocesso local com timeout real, manteve SSH e ingress reais. Dois timeouts: primeira amostra 01:28:35.288; segunda conclusão/condição satisfeita **01:29:06.630Z**. `strace -f` do processo não mostrou acesso à 6443, 8428, 8080 ou 9093; nenhuma entrada via ponte. O evento `readyz:firing` saiu com `ingress_http:200`. Entrega **de teste** ao canal interno existente, comentário #856 no t_018b0b31 verificado por leitura: **01:29:24Z**, ~17,4 s depois, incluindo encaminhamento via ferramenta do board. O Telegram de produção (único destinatário documentado: Vinícius) não foi chamado e não está certificado. O 526 e sua recuperação foram exercitados com fixture, não derrubando o origin.

## Não regressão e rollback

1. Repetir RED (sem sentinela) e GREEN; exigir testes explícitos de limites, PSI 120 s, hold ≥60 s, ausência/reset, duas perdas privadas, 526 independente, erro de auth, recovery, ruído e cascata sem suprimir novos impactos. Reexecutar suíte vmalert legada sem diff de regras.
2. Reproduzir 0 firings na baseline inicial e o resultado tardio do incidente. Manter a variante 1,7 GB/7,5% exclusivamente em sombra; comparar outras janelas de carga, PSI de memória/refaults e provas de impacto timestampadas antes de promover qualquer preditor. Para chamar de prevenção, exigir antecedência positiva em relação ao primeiro impacto verificável **depois de descontar a latência de entrega medida**, sem exceder 1 falso aviso/24 h em pelo menos sete dias comparáveis. Sem evidência, rotular diagnóstico/impacto, não prevenção.
3. Antes de ativar, exigir prova do receptor automático autorizado ≤120 s sob as falhas simuladas (sem alertar Vinícius), state/outbox explícitos, dedupe entre o destino real e a ponte legada para a mesma janela/host, sem inibir cascatas de outros nós, e watchdog do Mercúrio/collector. Validar comportamento se a própria Regulus, VCN, 1Password ou Mercúrio falhar. Não habilitar nada durante degradação; Leo aprova alteração em host/destino, Anúbis revisa, Atlas confirma saúde. O transiente desta fase termina por `--count`; rollback de futura ativação só por revert/config declarativa no Mercúrio, deixando stack e alertas legados intactos.
