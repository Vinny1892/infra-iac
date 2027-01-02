#!/usr/bin/env bash
# T5: slice TRANSIENT criada por StartTransientUnit via D-Bus (o que o kubelet
# com cgroup driver systemd faz com kubepods.slice), propriedade setada pelo
# "kubelet" (MemoryMax), e guard MemorySwapMax=0 por drop-in em diretorio de
# config, chegando com a slice ja viva. Depois, scope filho com swap=infinity
# (papel do sandbox /pause) sob pressao.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
UD="$HOME/.config/systemd/user"
CG=/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service
out() { printf '%s %s\n' "$(date -u +%T)" "$*"; }
S=c3kubepods.slice

busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager \
  StartTransientUnit 'ssa(sv)a(sa(sv))' "$S" fail 1 MemoryMax t 1500000000 0 >/dev/null
sleep 1
out "T5 criada: $(systemctl --user show $S -p Transient -p FragmentPath -p MemorySwapMax -p MemoryMax | tr '\n' ' ') cg.swap.max=$(cat $CG/$S/memory.swap.max 2>/dev/null || echo 'sem-cgroup-ainda')"

# segura a slice viva com um filho, como os pods seguram a kubepods.slice
systemd-run --user --quiet --unit=c3-t5-holder --slice=$S -p Type=exec /bin/sleep 300
out "T5 com filho: cg.swap.max=$(cat $CG/$S/memory.swap.max)"

install -d "$UD/$S.d"
printf '[Slice]\nMemorySwapMax=0\n' > "$UD/$S.d/99-noswap.conf"
systemctl --user daemon-reload
out "T5 apos drop-in+reload: $(systemctl --user show $S -p Transient -p MemorySwapMax -p DropInPaths | tr '\n' ' ') cg.swap.max=$(cat $CG/$S/memory.swap.max)"

# "kubelet" reaplica propriedade na slice transient (SetUnitProperties runtime): o guard sobrevive?
busctl --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager \
  SetUnitProperties 'sba(sv)' "$S" true 1 MemoryMax t 1400000000 >/dev/null
out "T5 apos SetUnitProperties(MemoryMax): MemoryMax=$(systemctl --user show $S -p MemoryMax --value) cg.swap.max=$(cat $CG/$S/memory.swap.max)"

# pressao: scope com swap infinito (sandbox) sob a slice guardada
U=c3-t5-sandbox
systemd-run --user --quiet --unit=$U --slice=$S -p MemoryMax=64M -p MemorySwapMax=infinity -p Type=exec \
  /usr/bin/python3 -I "$HERE/hog.py" 160 6 >/dev/null 2>&1
peak=0
for i in $(seq 1 40); do
  f="$CG/$S/$U.service/memory.swap.current"; [ -r "$f" ] && { v=$(cat "$f"); [ "$v" -gt "$peak" ] && peak=$v; }
  systemctl --user is-active --quiet $U || break; sleep 0.5
done
out "T5 CASE sandbox swap=infinity sob guard: peak_scope_swap=$peak result=$(systemctl --user show $U -p Result --value) slice.swap.current=$(cat $CG/$S/memory.swap.current)"
systemctl --user reset-failed $U 2>/dev/null

# daemon-reload extra (ex.: apt/unattended) nao derruba o guard
systemctl --user daemon-reload
out "T5 apos 2o reload: cg.swap.max=$(cat $CG/$S/memory.swap.max)"

# limpeza
systemctl --user stop c3-t5-holder 2>/dev/null
rm -f "$UD/$S.d/99-noswap.conf"; rmdir "$UD/$S.d"
systemctl --user daemon-reload
systemctl --user stop $S 2>/dev/null
out "fim"
