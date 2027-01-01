#!/usr/bin/env bash
# Coletor remoto do runner de capacidade da Regulus (t_c0b5a66b).
#
# Roda na vm-regulus como `ubuntu`, SEM sudo, enviado por stdin a cada tick:
#   ssh ... 'bash -s -- <targets> <journal_since> <journal_until>' < collect.sh
#
# Somente leitura: /proc, /sys/fs/cgroup, `systemctl show` e `journalctl` (o
# usuario ubuntu esta no grupo adm). Nao escreve nada no host, nao chama a API
# do K3s e nao precisa de privilegio novo. Saida: uma linha `chave valor...`
# por fato; o runner no Mercurio converte para NDJSON. Contadores saem crus;
# taxas sao calculadas no relatorio, nunca aqui (nada de imputar zero).
set -u
export LC_ALL=C

targets="${1:-}"        # nome=caminho_relativo;... (cache do runner, pode estar velho)
jsince="${2:-}"         # epoch; vazio = nao ler journal neste tick
juntil="${3:-}"

printf 'now %s\n' "$(date +%s.%N)"
printf 'boot_id %s\n' "$(cat /proc/sys/kernel/random/boot_id)"
awk '/^btime /{print "btime", $2}' /proc/stat
awk '/^(MemTotal|MemAvailable|MemFree|SwapTotal|SwapFree|Dirty|Writeback|Shmem):/{sub(":","",$1); print "mem", $1, $2}' /proc/meminfo
for p in cpu io memory; do
  awk -v p="$p" '{split($5,t,"="); print "psi", p, $1, t[2]}' "/proc/pressure/$p"
done
awk '/^cpu /{print "cpu", $2, $3, $4, $5, $6, $7, $8, $9}' /proc/stat
awk '/^(pswpin|pswpout|pgmajfault|oom_kill|workingset_refault_anon|workingset_refault_file|pgscan_direct|allocstall_normal) /{print "vm", $1, $2}' /proc/vmstat
awk 'NR>1{print "swap", $1, $2, $3, $4}' /proc/swaps
for d in /sys/block/zram*; do
  [ -r "$d/mm_stat" ] || continue
  printf 'zram %s %s\n' "${d##*/}" "$(cat "$d/mm_stat")"
done

# K3s: processo e cgroup do servico (heap Go vem do runner, guardado; aqui so RSS/anon).
pid=$(systemctl show k3s -p MainPID --value 2>/dev/null)
printf 'k3s_unit %s %s\n' "${pid:-0}" "$(systemctl show k3s -p NRestarts --value 2>/dev/null)"
if [ -n "$pid" ] && [ "$pid" != 0 ] && [ -r "/proc/$pid/status" ]; then
  awk '/^(VmRSS|RssAnon|RssFile|VmSwap):/{sub(":","",$1); print "k3s_proc", $1, $2}' "/proc/$pid/status"
  printf 'k3s_start %s\n' "$(awk '{print $22}' "/proc/$pid/stat")"
fi
cg=/sys/fs/cgroup/system.slice/k3s.service
if [ -r "$cg/memory.current" ]; then
  printf 'k3s_cg memory.current %s\n' "$(cat "$cg/memory.current")"
  printf 'k3s_cg memory.swap.current %s\n' "$(cat "$cg/memory.swap.current" 2>/dev/null || echo NA)"
  awk '/^(anon|file|inactive_file|active_file|workingset_refault_file) /{print "k3s_cg", $1, $2}' "$cg/memory.stat"
fi

# Guard de swap dos pods (C3): valor do ancestral e contagem por tipo de scope.
printf 'kubepods swap.max %s\n' "$(cat /sys/fs/cgroup/kubepods.slice/memory.swap.max 2>/dev/null || echo NA)"
printf 'kubepods swap.current %s\n' "$(cat /sys/fs/cgroup/kubepods.slice/memory.swap.current 2>/dev/null || echo NA)"

# Workloads: cache do runner; se algum caminho sumiu (pod recriado), redescobre
# pelo cmdline do primeiro processo do scope (sem API, sem crictl, sem sudo).
declare -A want=( [vmsingle]='/victoria-metrics-prod' [argocd-application-controller]='argocd-application-controller' [ai-memory]='ai-memory serve' )
declare -A path=()
IFS=';' read -r -a pairs <<< "$targets"
for kv in "${pairs[@]}"; do
  n=${kv%%=*}; p=${kv#*=}
  [ -n "$n" ] && [ -n "${want[$n]:-}" ] || continue
  d="/sys/fs/cgroup/kubepods.slice/$p"
  first=$(head -n1 "$d/cgroup.procs" 2>/dev/null)
  [ -n "$first" ] && tr '\0' ' ' < "/proc/$first/cmdline" 2>/dev/null | grep -qF -- "${want[$n]}" && path[$n]=$p
done
if [ "${#path[@]}" -lt "${#want[@]}" ]; then
  printf 'rediscover 1\n'
  while IFS= read -r d; do
    first=$(head -n1 "$d/cgroup.procs" 2>/dev/null); [ -n "$first" ] || continue
    cmd=$(tr '\0' ' ' < "/proc/$first/cmdline" 2>/dev/null)
    for n in "${!want[@]}"; do
      [ -z "${path[$n]:-}" ] && [[ "$cmd" == *"${want[$n]}"* ]] && path[$n]=${d#/sys/fs/cgroup/kubepods.slice/}
    done
  done < <(find /sys/fs/cgroup/kubepods.slice -name '*.scope' -type d 2>/dev/null)
fi
for n in "${!want[@]}"; do
  p=${path[$n]:-}
  if [ -z "$p" ]; then printf 'wl %s missing\n' "$n"; continue; fi
  d="/sys/fs/cgroup/kubepods.slice/$p"
  printf 'wl %s path %s\n' "$n" "$p"
  for f in memory.current memory.peak memory.swap.current memory.swap.max memory.max; do
    printf 'wl %s %s %s\n' "$n" "$f" "$(cat "$d/$f" 2>/dev/null || echo NA)"
  done
  awk -v n="$n" '/^(anon|file|inactive_file|active_file|workingset_refault_file|workingset_refault_anon) /{print "wl", n, $1, $2}' "$d/memory.stat" 2>/dev/null
  awk -v n="$n" '/^(oom|oom_kill|max|high) /{print "wl", n, "ev_"$1, $2}' "$d/memory.events" 2>/dev/null
  awk -v n="$n" '/^usage_usec /{print "wl", n, "cpu_usage_usec", $2}' "$d/cpu.stat" 2>/dev/null
done

# Baseline de locks/Kine (C5): contagem por categoria numa janela [since, until)
# do journal do k3s. Janela contigua controlada pelo runner: sem limite de
# 5.000 linhas, sem imprimir a mensagem (so a categoria).
if [ -n "$jsince" ] && [ -n "$juntil" ]; then
  out=$(timeout 8 journalctl -u k3s --no-pager -o cat --since "@$jsince" --until "@$juntil" \
        --grep='database is locked|Slow SQL|DeadlineExceeded|Handler timeout|[Cc]ompact' 2>/dev/null)
  rc=$?
  printf 'journal_rc %s\n' "$rc"
  printf '%s\n' "$out" | awk '
    /database is locked/{a["lock"]++}
    /Slow SQL/{a["slow_sql"]++}
    /DeadlineExceeded/{a["deadline"]++}
    /Handler timeout/{a["handler_timeout"]++}
    /[Cc]ompact/{a["compact"]++}
    END{printf "journal"; for (k in a) printf " %s=%d", k, a[k]; printf "\n"}'
fi
printf 'end 1\n'
