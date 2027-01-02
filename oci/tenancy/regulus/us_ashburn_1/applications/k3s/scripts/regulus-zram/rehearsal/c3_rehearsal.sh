#!/usr/bin/env bash
# Ensaio C3 rootless no Mercurio (isolado da Regulus/Danebola, custo zero).
# Usa o systemd --user (cgroup v2 com memory delegado) e o swap zram que o
# Mercurio ja tem. Reproduz a topologia do kubelet: slice "kubepods" transient
# criada pelo systemd + scopes filhos com MemorySwapMax=infinity (como os
# sandboxes /pause da Regulus) e =0 (como os containers de app).
#
# Casos:
#  CTRL  slice sem guard, scope swap=max         -> deve usar swap e sobreviver
#  T1    slice com drop-in MemorySwapMax=0 ANTES de existir, scope swap=max -> swap 0
#  T2    drop-in instalado DEPOIS da slice existir + daemon-reload          -> swap 0?
#  T3    scope swap=0 (app) sob slice sem guard                              -> swap 0
#  T4    revert: remove drop-in + daemon-reload com scope vivo               -> nao faz swapoff do host
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
UD="$HOME/.config/systemd/user"
CG=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service
HOG="$HERE/hog.py"
MAXMEM=64M      # limite do scope (anon acima disso so cabe em swap)
ALLOC=160       # MiB alocados
out() { printf '%s %s\n' "$(date -u +%T)" "$*"; }
swaps() { awk 'NR>1{printf "%s used=%sKiB ", $1, $4} END{print ""}' /proc/swaps; }

run_case() {  # nome slice swapmax_scope
  local name=$1 slice=$2 smax=$3 unit="c3-$1"
  systemd-run --user --quiet --unit="$unit" --slice="$slice" -p MemoryMax=$MAXMEM -p MemorySwapMax="$smax" \
    -p Type=exec /usr/bin/python3 -I "$HOG" $ALLOC 6 >/dev/null 2>&1
  local peak_swap=0 s p
  p="$CG/${slice}/${unit}.service"
  for i in $(seq 1 40); do
    if [ -r "$p/memory.swap.current" ]; then
      s=$(cat "$p/memory.swap.current"); [ "$s" -gt "$peak_swap" ] && peak_swap=$s
    fi
    systemctl --user is-active --quiet "$unit" || break
    sleep 0.5
  done
  local res ev
  res=$(systemctl --user show "$unit" -p Result --value); ev=$(systemctl --user show "$unit" -p ExecMainStatus --value)
  out "CASE $name slice=$slice scope.MemorySwapMax=$smax slice.swap.max=$(cat $CG/$slice/memory.swap.max 2>/dev/null) peak_scope_swap=$peak_swap result=$res exit=$ev"
  journalctl --user -u "$unit" -o cat --no-pager 2>/dev/null | grep -E 'allocated|touched|Killed|oom' | tail -2 | sed 's/^/    /'
  systemctl --user reset-failed "$unit" 2>/dev/null; systemctl --user stop "$unit" 2>/dev/null
}

out "kernel $(uname -r) swaps: $(swaps)"
out "delegated: $(cat $CG/cgroup.subtree_control)"

# CTRL
run_case ctrl c3ctl.slice infinity

# T1: guard declarado antes de a slice existir (como drop-in em /etc antes do kubelet criar kubepods.slice)
install -d "$UD/c3guard.slice.d"
printf '[Slice]\nMemorySwapMax=0\n' > "$UD/c3guard.slice.d/50-noswap.conf"
systemctl --user daemon-reload
run_case t1 c3guard.slice infinity
out "T1 drop-in efetivo: $(systemctl --user show c3guard.slice -p MemorySwapMax -p DropInPaths -p Transient | tr '\n' ' ')"

# T2: slice ja viva (transient, criada por scope ativo), drop-in chega depois
systemd-run --user --quiet --unit=c3-holder --slice=c3late.slice -p Type=exec /bin/sleep 300
out "T2 antes: c3late.slice swap.max=$(cat $CG/c3late.slice/memory.swap.max) transient=$(systemctl --user show c3late.slice -p Transient --value)"
install -d "$UD/c3late.slice.d"
printf '[Slice]\nMemorySwapMax=0\n' > "$UD/c3late.slice.d/50-noswap.conf"
systemctl --user daemon-reload
out "T2 depois do daemon-reload: swap.max=$(cat $CG/c3late.slice/memory.swap.max) unit=$(systemctl --user show c3late.slice -p MemorySwapMax --value)"
run_case t2 c3late.slice infinity

# T3: scope de app com 0 sob slice sem guard
run_case t3 c3ctl.slice 0

# T4: revert do guard com slice viva: remover drop-in + daemon-reload. Medir que o swap do host nao muda de tamanho/dispositivo.
before=$(swaps)
rm -f "$UD/c3late.slice.d/50-noswap.conf"; rmdir "$UD/c3late.slice.d"
systemctl --user daemon-reload
out "T4 revert guard: c3late.slice swap.max=$(cat $CG/c3late.slice/memory.swap.max) unit=$(systemctl --user show c3late.slice -p MemorySwapMax --value)"
out "T4 swaps antes: $before"
out "T4 swaps depois: $(swaps)"

# limpeza
systemctl --user stop c3-holder 2>/dev/null
rm -f "$UD/c3guard.slice.d/50-noswap.conf"; rmdir "$UD/c3guard.slice.d" 2>/dev/null
systemctl --user daemon-reload
out "fim; swaps: $(swaps)"
