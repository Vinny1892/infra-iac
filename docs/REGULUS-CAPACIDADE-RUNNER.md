# Regulus: runner de capacidade fora da API do K3s (t_c0b5a66b)

**track: platform · somente leitura · não é intervenção de capacidade.** Preparação pedida pelo gate Leo t_caa17456 (NO-GO) e pelos achados C5/C6 do Anúbis (t_e5738fe1). Nenhum zram, limite ou request muda; a Danebola não é tocada.

## O que coleta (Mercúrio → Regulus)

| Sinal | Fonte | Cadência | Depende da API do K3s? |
|---|---|---|---|
| MemAvailable, Dirty, Swap*, PSI cpu/io/memory (`total` em µs), `/proc/stat` (steal/idle), vmstat (refaults, pswpin/out, oom_kill, pgscan_direct), `/proc/swaps`, `mm_stat` de zram | SSH privado `ubuntu@10.20.1.108:62222`, **sem sudo** | 30 s | não |
| WS (`memory.current − inactive_file`), `memory.peak`, `memory.events` (oom_kill), swap do cgroup e CPU de vmsingle, argocd application-controller e ai-memory | cgroup do container, achado pelo `cmdline` do processo (sem API, sem crictl) | 30 s | não |
| K3s: MainPID, NRestarts, RssAnon/VmRSS, cgroup `k3s.service` (anon/file/refault/swap) | `/proc/<pid>/status` + cgroup | 30 s | não |
| Guard de swap dos pods: `kubepods.slice/memory.swap.{max,current}` | cgroup | 30 s | não |
| Locks/Kine: `database is locked`, `Slow SQL`, `DeadlineExceeded`, `Handler timeout`, `compact` | `journalctl -u k3s` em janela contígua `[since, until)` controlada pelo runner (sem teto de 5.000 linhas; só a categoria é contada) | 60 s | não |
| **SLI externo da API**: latência/resultado de `GET /readyz` e de um GET autenticado barato (`/api/v1/namespaces/kube-system`) | HTTPS direto na VCN, cert de cliente do kubeconfig do Mercúrio | 30 s | é o alvo; não passa pelo vmsingle |
| Heap Go do K3s (`go_gc_heap_live_bytes`, `heap_inuse`, `heap_alloc`, `next_gc`, RSS) — pedido do C2 | `GET /metrics` (~14 MB, filtrado em stream) | 5 min, **só** com readyz ok e MemAvailable ≥ 1,5 GB | sim, auxiliar; nunca é SLI |

Contadores saem crus. Taxas (PSI %, steal %) são calculadas no relatório, entre amostras válidas separadas por exatamente 60 s, do mesmo `boot_id`. Buraco ou reset não vira zero. Amostra falha é gravada com `ok=false` e conta contra a cobertura.

## Operação

```sh
# instalar/atualizar (user systemd do hermes no Mercúrio; sem sudo)
bash scripts/regulus-capacity/install.sh
systemctl --user status regulus-capacity-runner
# relatório (cobertura 60 s/30 s, quantis linear e nearest-rank, MemAvailable, WS, SLI, locks, heap)
python3 -I ~/.local/lib/regulus-capacity/runner.py report --start "$(date -ud '-48 hours' +%s)" --end "$(date -u +%s)"
# rollback: parar e remover a unit (dados ficam)
bash scripts/regulus-capacity/install.sh uninstall
```

- NDJSON diário em `~/.local/state/regulus-capacity/AAAA-MM-DD.ndjson`, retenção de 15 dias; `heartbeat` com o último tick.
- Chave `op://Lab-IAC/Mercurio SSH` lida **uma vez** por start, em `RuntimeDirectory` (tmpfs, 0700), apagada pelo systemd no stop. ControlMaster mantém uma conexão SSH; o custo por tick medido foi de ~140 ms com a conexão quente e ~2,2 s na primeira.
- Limites da unit: `CPUQuota=25%`, `MemoryMax=192M`, `Nice=10`.
- Privilégio: nenhum novo. Usa a chave e o kubeconfig que o Mercúrio já tem. O coletor não usa `sudo`, não escreve em `/sys`, `/proc` ou `/etc` (teste `ReadOnlyContractTest`).

## Gate (proposto para o re-QA; o gate Leo decide)

- Cobertura ≥95% em 48 h na grade de 60 s **e** na de 30 s (`host_60s`, `host_30s`, `ws_*_30s`), SLI tentado ≥95% e journal ≥95%.
- Método de quantil do gate: **nearest-rank** (o relatório traz também o linear, porque a cauda muda conforme o método; ver C1/C6).
- `memory.peak` por container é pico **real** desde a criação do cgroup (não depende da amostragem). Serve de teto observado para o C6, junto com WS em 30 s.

## Limitações conhecidas

- Se o Mercúrio cair, não há coleta. É buraco contabilizado, não zero.
- O SLI mede do Mercúrio (mesma VCN): não substitui a sonda do Cloudflare (526) da sentinela t_018b0b31.
- O heap Go exige API viva; na degradação, esse sinal some por desenho.
