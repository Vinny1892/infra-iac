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
check "S3 device rastreado" '[ "$(cat "$ZR_ROOT/run/regulus-zram/device")" = zram1 ]'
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
check "S9 pod_swap -> abort gravado" 'grep -q pod_swap "$ZR_ROOT/var/lib/regulus-zram/abort"'
check "S9 efetivo absent mesmo com desired=present" '[ "$(st effective)" = absent ]'
check "S9 drenagem guardada (1800 < 300+1536): sem swapoff" '[ "$(ncalls swapoff)" = 0 ] && [ "$(st state)" = draining_blocked ]'
mem 2000; for i in 1 2 3 4 5; do tick; done
check "S9 com folga drena sozinho" '[ "$(ncalls swapoff)" = 1 ]'
check "S9 clear-abort permitido depois de drenar" 'run clear-abort >/dev/null && [ ! -f "$ZR_ROOT/var/lib/regulus-zram/abort" ]'

# --- S10 guard perdido com device ativo
setup; activate; used 100; mem 4000
echo max > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.max"; tick
check "S10 guard_lost -> abort" 'grep -q guard_lost "$ZR_ROOT/var/lib/regulus-zram/abort"'

# --- S11 swap-in sustentado
setup; activate; used 200; mem 4000
p=0; for i in 1 2 3 4 5 6; do p=$((p+1000)); printf 'pswpin %s\npswpout 0\n' $p > "$ZR_ROOT/proc/vmstat"; tick; done
check "S11 swapin_sustained -> abort" 'grep -q swapin_sustained "$ZR_ROOT/var/lib/regulus-zram/abort"'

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

# --- S16 (M1, Troia t_3bf212ea) numericos do desired.env: octal/overflow nao furam piso nem teto
setenv() { sed -i "s/^$1=.*/$1=$2/" "$ZR_ROOT/etc/regulus-zram/desired.env"; grep -q "^$1=" "$ZR_ROOT/etc/regulus-zram/desired.env" || echo "$1=$2" >> "$ZR_ROOT/etc/regulus-zram/desired.env"; }
setup; activate; used 900; mem 2000; desired absent; setenv RESERVE_MIB 02000
for i in 1 2 3 4 5 6 7; do tick; done
check "S16 RESERVE_MIB=02000 (octal) nao vira reserva de 1024: sem swapoff com 2000 < 900+1536" '[ "$(ncalls swapoff)" = 0 ] && [ "$(st state)" = draining_blocked ]'
setup; activate; used 900; mem 1000; desired absent; setenv RESERVE_MIB 18446744073709551615
for i in 1 2 3 4 5 6 7; do tick; done
check "S16 RESERVE_MIB=18446744073709551615 (overflow) nao pula o piso: sem swapoff" '[ "$(ncalls swapoff)" = 0 ]'
check "S16 overflow nao gera erro de expressao inteira" '! grep -q "integer expression" "$T/log"'
setup; setenv ZRAM_SIZE_MIB 99999999999999999999; activate
check "S16 ZRAM_SIZE_MIB=99999999999999999999 -> default 512M (teto nao pulado)" 'grep -q "zramctl --find --size 512M" "$CALLS" && ! grep -q "9999" "$CALLS"'
setup; setenv ZRAM_SIZE_MIB 08; activate
check "S16 ZRAM_SIZE_MIB=08 (zero a esquerda) -> default 512M" 'grep -q "zramctl --find --size 512M" "$CALLS"'
setup; activate; used 900; mem 2000; desired absent; setenv RESERVE_MIB 08
for i in 1 2 3 4 5 6; do tick; done
check "S16 RESERVE_MIB=08 -> default 1536: sem swapoff" '[ "$(ncalls swapoff)" = 0 ]'
setup; activate; used 900; mem 3000; desired absent; setenv READ_MIN_GAP 0; setenv READ_MAX_GAP 999999
tick; tick; tick 150; tick; tick
check "S16 READ_MAX_GAP=999999 nao aceita buraco de 150 s (teto 90)" '[ "$(ncalls swapoff)" = 0 ]'
setup; activate; used 900; mem 3000; desired absent; setenv READ_MIN_GAP 1
for i in 1 2 3 4 5 6 7; do tick 10; done
check "S16 READ_MIN_GAP=1 nao aceita leituras a cada 10 s (piso 50)" '[ "$(ncalls swapoff)" = 0 ]'
setup; activate; used 200; mem 4000; setenv SWAPIN_ABORT_PAGES_PER_MIN 999999; setenv SWAPIN_ABORT_READS 999999
p=0; for i in 1 2 3 4 5 6; do p=$((p+1000)); printf 'pswpin %s\npswpout 0\n' $p > "$ZR_ROOT/proc/vmstat"; tick; done
check "S16 limiares de swap-in nao afrouxam por config (teto 256 pag/5 leituras)" '[ -n "$(st abort)" ] && [ "$(st effective)" = absent ]'

# --- S17 (M2) reboot: device de outro dono com o mesmo nome nunca e drenado/resetado
reboot_host() {  # /run e tmpfs e o zram e volatil; /var/lib persiste
  rm -rf "${ZR_ROOT:?}/run"; mkdir -p "$ZR_ROOT/run"
  head -n1 "$ZR_ROOT/proc/swaps" > "$ZR_ROOT/proc/swaps.n" && mv "$ZR_ROOT/proc/swaps.n" "$ZR_ROOT/proc/swaps"
  rm -rf "${ZR_ROOT:?}/sys/block/"*
  printf 'pswpin 0\npswpout 0\n' > "$ZR_ROOT/proc/vmstat"
}
foreign_zram() { mkdir -p "$ZR_ROOT/sys/block/$1"; printf '/dev/%s\tpartition\t524284\t102400\t5\n' "$1" >> "$ZR_ROOT/proc/swaps"; }
setup; activate; used 100; mem 4000
reboot_host; foreign_zram zram1; : > "$CALLS"; desired absent
for i in 1 2 3 4 5 6 7; do tick; done
check "S17 reboot + zram1 de terceiro: zero swapoff" '[ "$(ncalls swapoff)" = 0 ]'
check "S17 reboot + zram1 de terceiro: zero reset" '! grep -q "zramctl --reset" "$CALLS"'
check "S17 reboot: nada rastreado -> idle" '[ "$(st state)" = idle ] && [ -z "$(st device)" ]'
check "S17 nada de device rastreado em /var/lib (persistente)" '[ ! -e "$ZR_ROOT/var/lib/regulus-zram/device" ]'
setup; activate
check "S17 device rastreado gravado em /run/regulus-zram/device" '[ "$(cat "$ZR_ROOT/run/regulus-zram/device" 2>/dev/null)" = zram1 ]'
setup; mkdir -p "$ZR_ROOT/var/lib/regulus-zram"; echo zram1 > "$ZR_ROOT/var/lib/regulus-zram/device"; foreign_zram zram1
for i in 1 2 3 4 5 6; do tick; done
check "S17 arquivo legado /var/lib/.../device e ignorado (sem swapoff/reset)" '[ "$(ncalls swapoff)" = 0 ] && ! grep -q "zramctl --reset" "$CALLS"'

# --- S18 (M3) abort persiste ao reboot; so clear-abort rearma
setup; activate; used 300; mem 4000
echo 4096 > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.current"; tick
check "S18 abort gravado em /var/lib/regulus-zram/abort" 'grep -q pod_swap "$ZR_ROOT/var/lib/regulus-zram/abort" 2>/dev/null'
echo 0 > "$ZR_ROOT/sys/fs/cgroup/kubepods.slice/memory.swap.current"
for i in 1 2 3 4 5; do tick; done
check "S18 drenou pelo caminho guardado" '[ "$(ncalls swapoff)" = 1 ]'
reboot_host; : > "$CALLS"
for i in 1 2 3; do tick; done
check "S18 reboot com desired=present NAO reativa (sem swapon)" '[ "$(ncalls swapon)" = 0 ] && [ "$(st effective)" = absent ]'
check "S18 status mostra o abort depois do reboot" '[ -n "$(st abort)" ]'
run clear-abort >/dev/null; tick
check "S18 so clear-abort rearma: ativa de novo" '[ "$(ncalls swapon)" = 1 ] && [ ! -f "$ZR_ROOT/var/lib/regulus-zram/abort" ]'

# --- S19 endurecimento (baixos B1, B2, B4, B5 da Troia)
SVC="$DIR/regulus-zram-ctl.service"
check "S19/B2 unit limpa ZR_ROOT/ZR_NOW" 'grep -qx "UnsetEnvironment=ZR_ROOT ZR_NOW" "$SVC"'
check "S19/B4 unit com NoNewPrivileges, PrivateNetwork, IPAddressDeny e ProtectSystem=strict" 'grep -qx "NoNewPrivileges=yes" "$SVC" && grep -qx "PrivateNetwork=yes" "$SVC" && grep -qx "IPAddressDeny=any" "$SVC" && grep -qx "ProtectSystem=strict" "$SVC"'
check "S19/B4 capabilities so SYS_ADMIN e SYS_MODULE" 'grep -qx "CapabilityBoundingSet=CAP_SYS_ADMIN CAP_SYS_MODULE" "$SVC"'
check "S19/B4 /run/regulus-zram preservado entre execucoes (device rastreado)" 'grep -qx "RuntimeDirectory=regulus-zram" "$SVC" && grep -qx "RuntimeDirectoryPreserve=yes" "$SVC" && grep -qx "StateDirectory=regulus-zram" "$SVC"'
check "S19/B4 sem PrivateDevices/ProtectKernelModules/ProtectKernelTunables (quebram zram/modprobe)" '! grep -qE "^(PrivateDevices|ProtectKernelModules|ProtectKernelTunables)=" "$SVC"'
ZFN=$(awk "/^install_zram_ctl\\(\\)/,/^}/" "$DEPLOY")
check "S19/B1 payload sem caminho fixo em /tmp e com sha256 conferido no remoto" '! grep -q "/tmp/regulus-zram" <<<"$ZFN" && grep -q "sha256sum -c" <<<"$ZFN" && grep -q "sudo bash -s --" <<<"$ZFN"'
check "S19/B5 uninstall tambem recusa a danebola" '[ "$(grep -c "danebola vedada" <<<"$ZFN")" -ge 2 ]'

printf '\n%s ok, %s falhas\n' "$pass" "$fail"
[ "$fail" = 0 ]
