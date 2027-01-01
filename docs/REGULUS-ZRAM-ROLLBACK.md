# Regulus: rollback do zram root sem humano + ensaio NoSwap (t_c0b5a66b)

**track: platform · preparação, NÃO instala nada.** O merge deste PR não muda produção. Instalar (`deploy.sh zram-ctl`) é uma mudança de produção separada: exige novo gate Leo (≥48 h do runner, PSI CPU p95 < 20%, C3/C4 provados) e **revisão da Troia**, porque põe uma unit root no host. A Danebola está fora: a função nem resolve o IP dela e o script remoto aborta se `hostname` for danebola.

## Peças

| Arquivo (em `applications/k3s/scripts/regulus-zram/`) | Papel |
|---|---|
| `desired.env` | Fonte da verdade declarativa. Default do repo: `ZRAM_STATE=absent`. |
| `regulus-zram-ctl` | Controlador root, idempotente. Cria/drena **só** o device que ele mesmo criou. |
| `regulus-zram-ctl.service` / `.timer` | Oneshot a cada ~60 s, **sem `ExecStop`**. |
| `kubepods-noswap.conf` | Guard C3: drop-in `MemorySwapMax=0` na `kubepods.slice` (transient do kubelet). |
| `rehearsal/` | Ensaio C3 rootless reproduzível (Mercúrio) + saídas. |

## Como o revert acontece sem humano e sem swapoff implícito (C4)

1. **Revert declarativo.** PR com `ZRAM_STATE=absent` + `deploy.sh --use-mercurio-key zram-ctl`, executado por agente com a chave dedicada do Mercúrio. Não depende do Vinícius nem de credencial compartilhada.
2. **Aborto automático no host.** Com o device ativo, o próprio ctl grava `/var/lib/regulus-zram/abort` e passa o estado efetivo para `absent` quando: (a) o guard some (`kubepods.slice memory.swap.max != 0`); (b) algum pod usa swap (`memory.swap.current > 0`, ou valor ilegível); ou (c) há swap-in sustentado (> 256 páginas/leitura em 5 leituras seguidas). O abort é **persistente**: um reboot não rearma (M3 da Troia).
3. **Drenagem guardada.** `swapoff /dev/zramN`, só do device rastreado, nunca `-a`, exige `MemAvailable ≥ swap usado lógico (/proc/swaps) + 1536 MiB` em **5 leituras consecutivas** espaçadas de 50–90 s, mais uma releitura imediatamente antes. Uma leitura ruim, um buraco ou uma leitura do kernel inválida zera a série ou bloqueia (fail-closed). Os pisos e tetos (1536 MiB, 5 leituras, janela de 50–90 s, teto de 1 GiB, limiares de swap-in) não afrouxam por config: os numéricos do `desired.env` só valem em decimal `^[1-9][0-9]{0,5}$` (zero à esquerda seria octal no bash; 20 dígitos estouram o inteiro). Fora disso, vale o default (M1 da Troia).
   O device rastreado fica em `/run/regulus-zram/device` (tmpfs), com a mesma vida do zram: depois de um reboot, nenhum `zramN` de terceiro é tratado como nosso (M2 da Troia). O `RuntimeDirectoryPreserve=yes` da unit mantém o registro entre as execuções do oneshot.
4. **Sem swapoff implícito.** O device não é swap unit do systemd nem vem do zram-generator. Parar, desabilitar ou remover a unit, ou apagar o `desired.env` (que vira `absent` guardado), não desliga swap. `zram-ctl-uninstall` recusa enquanto houver device nosso em `/proc/swaps`. Se o swapoff falhar, o device é preservado (sem reset) e o estado vira `swapoff_failed`.
5. **Rearme** (`clear-abort`) só com o device fora do swap, e por decisão nova. É o único caminho que remove o abort.

A unit roda com sandbox (`NoNewPrivileges`, `PrivateNetwork`, `IPAddressDeny=any`, `ProtectSystem=strict` + `ReadWritePaths` só dos dois diretórios de estado, `CapabilityBoundingSet=CAP_SYS_ADMIN CAP_SYS_MODULE`) e `UnsetEnvironment=ZR_ROOT ZR_NOW`. **Não** usa `PrivateDevices`, `ProtectKernelModules` nem `ProtectKernelTunables`, que quebram o zram e o modprobe. O sandbox só foi validado com `systemd-analyze verify`; o ensaio com root do gate de instalação precisa provar `modprobe`/`zramctl`/`mkswap`/`swapon`/`swapoff` dentro dele. A entrega manda o payload como argumento do `bash` root, que o decodifica num `mktemp -d` próprio e confere o sha256 antes de extrair (sem `/tmp` fixo).

Estado legível sem sudo em `/run/regulus-zram/status` (o runner pode coletar).

## Evidência

- `tests/regulus_zram_ctl_test.sh`: 68 casos em fake root com shims (S1–S19), incluindo o limiar exato (2559 MiB não drena com 1024 usados; 2560 drena após 5 leituras), série quebrada, buraco de 150 s, aborto por swap em pod/guard perdido/swap-in, swapoff falho sem reset, uninstall recusado e contrato estático. S16–S18 cobrem M1–M3 da Troia (octal/overflow no `desired.env`, reboot com zram de terceiro, abort que sobrevive ao reboot) e falharam no head `f994050` (21 falhas) antes da correção. Teste de mutação: remover a guarda ou o piso de leituras faz casos falharem.
- **Ensaio C3 rootless** (Mercúrio, kernel 6.17, zram real, systemd --user com memory delegado; custo zero; nunca Regulus/Danebola): sem guard, um scope `MemorySwapMax=infinity` usou 105 MB de swap. Com o drop-in na slice, swap 0 e oom-kill, tanto com o drop-in instalado antes quanto depois de a slice existir (o `daemon-reload` aplica na slice viva), e também em slice **transient criada por D-Bus** (como a `kubepods.slice`), mesmo depois de `SetUnitProperties(MemoryMax)` e de um segundo reload. Remover o drop-in não altera o swap do host.
- **Mapeamento na Regulus** (somente leitura, sem sudo, 01/01 01:50Z): 35 scopes `swap.max=max` = 35 processos `/pause` (sandboxes) e 40 scopes `0` = 40 containers de app. O guard no ancestral cobre exatamente os 35 sandboxes.

## O que AINDA não está provado (e por quê)

- **`swapoff` real e kubelet real.** O ensaio rootless não tem root: não executa `swapon/swapoff` nem roda o kubelet do K3s v1.36.7 (NoSwap + drop-in na `kubepods.slice` real, recriação de pods, restart do k3s). Não existe ambiente isolado com root a custo zero: a cota A1 da tenancy está toda em uso e o block storage já passa dos 200 GB grátis. Um ensaio completo precisa de uma VM efêmera, que é decisão de custo (estimativa no card t_c0b5a66b).
