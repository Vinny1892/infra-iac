#!/usr/bin/env bash
# Testes do regulus-zram-ctl (t_c0b5a66b, entrega 2/C4) em fake root, com shims
# de swapon/swapoff/zramctl/mkswap/modprobe. Nao precisa de root e nao toca swap real.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR="$ROOT/oci/tenancy/regulus/us_ashburn_1/applications/k3s/scripts/regulus-zram"
CTL="$DIR/regulus-zram-ctl"
fail=0; pass=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1 :: $2"; fi; }

setup() {
  T=$(mktemp -d); export ZR_ROOT="$T/root"
  mkdir -p "$ZR_ROOT"/{etc/regulus-zram,proc,sys/fs/cgroup/kubepods.slice,sys/block,var/lib,run} "$T/bin"
  cp "$DIR/desired.env" "$ZR_ROOT/etc/regulus-zram/desired.env"
  printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$ZR_ROOT/proc/swaps"
  printf 'pswpin 0\npswpout 0\n' > "$ZR_ROOT/proc/vmstat"
  echo 0 > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.max"
  echo 0 > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.current"
  mem 4000
  export CALLS="$T/calls"; : > "$CALLS"
  for c in swapon swapoff zramctl mkswap modprobe; do
    cat > "$T/bin/$c" <<EOF
#!/usr/bin/env bash
echo "$c \$*" >> "\$CALLS"
case "$c" in
  zramctl) if [ "\$1" = --find ]; then mkdir -p "\$ZR_ROOT/sys/block/zram1"; echo /dev/zram1; fi
           if [ "\$1" = --reset ]; then rm -rf "\$ZR_ROOT/sys/block/\${2#/dev/}"; fi ;;
  swapon)  printf '%s\tpartition\t524284\t0\t100\n' "\${@: -1}" >> "\$ZR_ROOT/proc/swaps" ;;
  swapoff) [ -f "\$ZR_ROOT/swapoff_fails" ] && exit 1
           grep -v "^\$1[[:space:]]" "\$ZR_ROOT/proc/swaps" > "\$ZR_ROOT/proc/swaps.n"; mv "\$ZR_ROOT/proc/swaps.n" "\$ZR_ROOT/proc/swaps" ;;
esac
exit 0
EOF
    chmod +x "$T/bin/$c"
  done
  export PATH="$T/bin:$PATH"
  export ZR_NOW=1800000000
}
mem()   { printf 'MemTotal: 8103124 kB\nMemAvailable: %s kB\n' "$(( $1 * 1024 ))" > "$ZR_ROOT/proc/meminfo"; }
used()  { awk -v u="$(( $1 * 1024 ))" 'NR==1{print; next} {$4=u; print}' OFS='\t' "$ZR_ROOT/proc/swaps" > "$ZR_ROOT/proc/swaps.n" && mv "$ZR_ROOT/proc/swaps.n" "$ZR_ROOT/proc/swaps"; }
desired() { sed -i "s/^ZRAM_STATE=.*/ZRAM_STATE=$1/" "$ZR_ROOT/etc/regulus-zram/desired.env"; }
run()   { bash "$CTL" "${@:-reconcile}" 2>>"$T/log"; }
tick()  { ZR_NOW=$((ZR_NOW + ${1:-60})); export ZR_NOW; run; }
st()    { awk -F= -v k="$1" '$1==k{print $2}' "$ZR_ROOT/run/regulus-zram/status"; }
ncalls(){ grep -c "^$1" "$CALLS"; }
activate() { desired present; run; }

# --- S1 default do repo: absent, nada a fazer
setup; run
check "S1 default absent -> idle" '[ "$(st state)" = idle ]'
check "S1 nenhuma chamada privilegiada" '[ ! -s "$CALLS" ]'
check "S1 default do repo e ZRAM_STATE=absent" 'grep -qx "ZRAM_STATE=absent" "$DIR/desired.env"'

# --- S2 ativacao recusada sem guard de pods
setup; echo max > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.max"; activate
check "S2 guard=max -> blocked" '[ "$(st state)" = blocked ]'
check "S2 sem swapon" '[ "$(ncalls swapon)" = 0 ]'

# --- S3 ativacao com guard
setup; activate
check "S3 ativou zram1" '[ "$(st state)" = activated ] && grep -q "^/dev/zram1" "$ZR_ROOT/proc/swaps"'
check "S3 device rastreado" '[ "$(cat "$ZR_ROOT/var/lib/regulus-zram/device")" = zram1 ]'
check "S3 zramctl --find --size 512M" 'grep -q "zramctl --find --size 512M --algorithm zstd" "$CALLS"'

# --- S4 revert com RAM insuficiente: nunca swapoff
setup; activate; used 900; mem 2000; desired absent
for i in $(seq 1 10); do tick; done
check "S4 draining_blocked" '[ "$(st state)" = draining_blocked ]'
check "S4 zero swapoff em 10 leituras (2000 < 900+1536)" '[ "$(ncalls swapoff)" = 0 ]'

# --- S5 revert com folga: 4 leituras esperam, 5a faz swapoff SO do device
setup; activate; used 900; mem 3000; desired absent
for i in 1 2 3 4; do tick; done
check "S5 4 leituras -> draining_wait, sem swapoff" '[ "$(st state)" = draining_wait ] && [ "$(ncalls swapoff)" = 0 ]'
tick
check "S5 5a leitura estavel -> swapoff /dev/zram1" 'grep -qx "swapoff /dev/zram1" "$CALLS"'
check "S5 nunca swapoff -a" '! grep -q "swapoff -a" "$CALLS"'
check "S5 drained e reset depois do swapoff" '[ "$(st state)" = drained ] && grep -q "zramctl --reset /dev/zram1" "$CALLS"'
tick
check "S5 proximo ciclo idle" '[ "$(st state)" = idle ]'

# --- S6 limiar exato: usado+1536 MiB passa; 1 KiB a menos nao
setup; activate; used 1024; mem 2559; desired absent
for i in 1 2 3 4 5 6; do tick; done
check "S6 2559 MiB < 1024+1536 -> sem swapoff" '[ "$(ncalls swapoff)" = 0 ]'
mem 2560; for i in 1 2 3 4 5; do tick; done
check "S6 2560 MiB = 1024+1536 -> swapoff apos 5 leituras" '[ "$(ncalls swapoff)" = 1 ]'

# --- S7 leitura ruim no meio zera a serie
setup; activate; used 900; mem 3000; desired absent
tick; tick; tick; mem 2000; tick; mem 3000; tick; tick; tick; tick
check "S7 falha no meio -> ainda sem swapoff apos 4 boas" '[ "$(ncalls swapoff)" = 0 ]'
tick
check "S7 5 boas seguidas -> swapoff" '[ "$(ncalls swapoff)" = 1 ]'

# --- S8 buraco > 90 s invalida a serie
setup; activate; used 900; mem 3000; desired absent
tick; tick; tick 150; tick; tick
check "S8 gap de 150 s -> sem swapoff" '[ "$(ncalls swapoff)" = 0 ]'

# --- S9 aborto sem humano: swap em pod
setup; activate; used 300; mem 1800
echo 4096 > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.current"
tick
check "S9 pod_swap -> abort gravado" 'grep -q pod_swap "$ZR_ROOT/run/regulus-zram/abort"'
check "S9 efetivo absent mesmo com desired=present" '[ "$(st effective)" = absent ]'
check "S9 drenagem guardada (1800 < 300+1536): sem swapoff" '[ "$(ncalls swapoff)" = 0 ] && [ "$(st state)" = draining_blocked ]'
mem 2000; for i in 1 2 3 4 5; do tick; done
check "S9 com folga drena sozinho" '[ "$(ncalls swapoff)" = 1 ]'
check "S9 clear-abort permitido depois de drenar" 'run clear-abort >/dev/null && [ ! -f "$ZR_ROOT/run/regulus-zram/abort" ]'

# --- S10 guard perdido com device ativo
setup; activate; used 100; mem 4000
echo max > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.max"; tick
check "S10 guard_lost -> abort" 'grep -q guard_lost "$ZR_ROOT/run/regulus-zram/abort"'

# --- S11 swap-in sustentado
setup; activate; used 200; mem 4000
p=0; for i in 1 2 3 4 5 6; do p=$((p+1000)); printf 'pswpin %s\npswpout 0\n' $p > "$ZR_ROOT/proc/vmstat"; tick; done
check "S11 swapin_sustained -> abort" 'grep -q swapin_sustained "$ZR_ROOT/run/regulus-zram/abort"'

# --- S12 swapoff falha: preserva device, sem reset
setup; activate; used 100; mem 4000; desired absent; touch "$ZR_ROOT/swapoff_fails"
for i in 1 2 3 4 5; do tick; done
check "S12 swapoff_failed" '[ "$(st state)" = swapoff_failed ]'
check "S12 sem reset do device" '! grep -q "zramctl --reset" "$CALLS"'

# --- S13 uninstall recusado com device ativo; remover desired.env = absent guardado
setup; activate; used 100; mem 4000
check "S13 uninstall-check recusa com swap ativo" '! run uninstall-check >/dev/null 2>&1'
rm -f "$ZR_ROOT/etc/regulus-zram/desired.env"; tick
check "S13 sem desired.env -> absent, mas sem swapoff imediato" '[ "$(ncalls swapoff)" = 0 ] && [ "$(st state)" = draining_wait ]'

# --- S14 pisos nao afrouxam por config
setup; activate; used 900; mem 2000; desired absent
sed -i 's/^RESERVE_MIB=.*/RESERVE_MIB=100/; s/^STABLE_READS=.*/STABLE_READS=1/' "$ZR_ROOT/etc/regulus-zram/desired.env"
for i in 1 2 3; do tick; done
check "S14 RESERVE_MIB=100 ignorado (piso 1536)" '[ "$(ncalls swapoff)" = 0 ]'
mem 3000; tick; tick
check "S14 STABLE_READS=1 ignorado: 2 leituras boas nao bastam (piso 5)" '[ "$(ncalls swapoff)" = 0 ]'
setup; sed -i 's/^ZRAM_SIZE_MIB=.*/ZRAM_SIZE_MIB=4096/' "$ZR_ROOT/etc/regulus-zram/desired.env"; activate
check "S14 ZRAM_SIZE_MIB=4096 truncado no teto 1024" 'grep -q "zramctl --find --size 1024M" "$CALLS"'

# --- S15 contrato estatico: revert nao pode ter swapoff implicito
check "S15 service sem ExecStop" '! grep -q "^ExecStop" "$DIR/regulus-zram-ctl.service"'
check "S15 service oneshot" 'grep -qx "Type=oneshot" "$DIR/regulus-zram-ctl.service"'
check "S15 sem swap unit/zram-generator no pacote" '! ls "$DIR" | grep -qE "\.swap$|zram-generator"'
check "S15 ctl nunca chama swapoff -a nem reboot" '! grep -vE "^\s*#" "$CTL" | grep -qE "swapoff -a|swapoff --all|reboot|systemctl (stop|restart)"'
check "S15 guard de pods declara MemorySwapMax=0" 'grep -qx "MemorySwapMax=0" "$DIR/kubepods-noswap.conf"'
DEPLOY="$ROOT/oci/tenancy/regulus/us_ashburn_1/applications/k3s/deploy.sh"
check "S15 deploy.sh zram-ctl so mira a vm-regulus" 'awk "/^install_zram_ctl\\(\\)/,/^}/" "$DEPLOY" | grep -q "get_vm_ip" && ! awk "/^install_zram_ctl\\(\\)/,/^}/" "$DEPLOY" | grep -q "danebola_ip"'
check "S15 uninstall do deploy.sh passa pelo uninstall-check" 'awk "/^install_zram_ctl\\(\\)/,/^}/" "$DEPLOY" | grep -q "uninstall-check"'

printf '\n%s ok, %s falhas\n' "$pass" "$fail"
[ "$fail" = 0 ]
