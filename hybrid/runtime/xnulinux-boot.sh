#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On Linux: boot the hosted macOS. Builds fki.ko and xnu.ko against the running kernel by default, starts the guest network
# and GPU bridge when configured, and loads xnu.ko on the disk mk-macvm-disk.sh made. Returns once XNU is running; xnu.ko stays loaded until the hosted
# system halts or `xnulinux-boot.sh stop` ends it.
#
# Usage: xnulinux-boot.sh            boot it and return once XNU runs
#        xnulinux-boot.sh --wait     boot it and stay until the run ends (systemd: scripts/install-service.sh); the run's
#                                    kernel log goes to /var/log/xnulinux/, the exit status says how it ended
#        xnulinux-boot.sh stop       end it (the disk synced first)
#        xnulinux-boot.sh --check    check the boot inputs and configured memory, without loading modules
#
# Configuration: environment defaults, then XNULINUX_CONFIG (/etc/xnulinux.conf), then MAC_CONFIG
# (/var/tmp/mac.conf, written by mk-macvm-disk.sh: ROOT_UUID, BOOT_UUID).
#   DISK (/var/tmp/mac.img)  RAM_MB (7900)  BOOTARGS  CONSOLE_IN (/var/tmp/console-in)  INPUT_IN (/var/tmp/xnu-input)
#   For DISK=/dev/VG/LV set GUEST_LV_UUID and GUEST_DISK_IDENTITY (see docs/production.md).
#   FB_DUMP (/var/tmp/xnu-fb.raw)  KEYSTORE (/var/tmp/xnu-keystore.bin)  TRUSTCACHE (xnu/trustcache-mac.bin)
#   IMAGE (xnu/kc.bin: the kernel collection under /lib/firmware)  GPU (auto|off|msm)  CPUS (1: the hosted system's CPUs)  XNU_ARGS (more xnu.ko parameters)
#   MODULE_DIR (prebuilt fki.ko and xnu.ko)  FKI_MEMORY (carve|cma)  NETWORK (on|off|nft)  CPU_BASE (first Linux CPU, 0)
#   GPU=msm requires DRM_DAEMON (prebuilt xnudrmd) and DRM_RENDER_NODE (/dev/dri/renderD128).
#   Set DRM_FRAME_SOCKET to enable the publisher and optional DRM_FRAME_SOCKET_LOWER for head 1. DRM_FRAME_UID defaults to the launcher's Linux UID.
#   MSM_SHMEM_WITHIN_SIZE=1 opts into host-wide shmem THP while the MSM bridge is running.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -n "${XNULINUX_CONFIG:-}" ]; then
  . "$XNULINUX_CONFIG"
elif [ "${1:-}" != stop ] && [ -f /etc/xnulinux.conf ]; then
  . /etc/xnulinux.conf
fi
xnu_loading() { pgrep -f '[i]nsmod .*/xnu\.ko( |$)' >/dev/null; }
if [ "${1:-}" = stop ]; then	# end the running hosted system (its disk synced first) and remove xnu.ko
  if ! lsmod | grep -q '^xnu '; then
    sudo systemctl stop xnudrmd 2>/dev/null || true
    echo "no hosted system is running"; exit 0
  fi
  printf 'sync\n' >> "${CONSOLE_IN:-/var/tmp/console-in}"; sleep 3
  echo 1 | sudo tee /sys/module/xnu/parameters/stop_run >/dev/null
  # every XNU CPU sees the stop at its next host call; one in a long one (disk I/O while the VM shuts down) takes a while
  for _ in $(seq 1 600); do xnu_loading || break; sleep 0.2; done
  if lsmod | grep -q '^xnu '; then sudo rmmod xnu; fi
  sudo systemctl stop xnudrmd 2>/dev/null || true
  echo "hosted system stopped"
  exit
fi
WAIT=0; [ "${1:-}" = --wait ] && WAIT=1
MAC_CONFIG=${MAC_CONFIG:-/var/tmp/mac.conf}
[ -f "$MAC_CONFIG" ] && . "$MAC_CONFIG"
DISK=${DISK:-/var/tmp/mac.img}; RAM_MB=${RAM_MB:-7900}; GPU=${GPU:-auto}; CPUS=${CPUS:-1}
CPU_BASE=${CPU_BASE:-0}
CONSOLE_IN=${CONSOLE_IN:-/var/tmp/console-in}; INPUT_IN=${INPUT_IN:-/var/tmp/xnu-input}; FB_DUMP=${FB_DUMP:-/var/tmp/xnu-fb.raw}
KEYSTORE=${KEYSTORE:-/var/tmp/xnu-keystore.bin}; TRUSTCACHE=${TRUSTCACHE:-xnu/trustcache-mac.bin}; IMAGE=${IMAGE:-xnu/kc.bin}
BOOTARGS=${BOOTARGS:-amfi_get_out_of_my_way=1 lp-sip0=2050}
FKI_MEMORY=${FKI_MEMORY:-carve}; NETWORK=${NETWORK:-on}
: "${ROOT_UUID:?no ROOT_UUID ($MAC_CONFIG from mk-macvm-disk.sh)}" "${BOOT_UUID:?no BOOT_UUID}"

DRM_RENDER_NODE=${DRM_RENDER_NODE:-/dev/dri/renderD128}
DRM_ARGS=()
DRM_UNIT_ARGS=()
if [ "$GPU" = msm ]; then
  DRM_DAEMON=${DRM_DAEMON:-/usr/local/libexec/xnudrmd}
  if [[ "$DRM_DAEMON" != /* ]] || [ ! -c "$DRM_RENDER_NODE" ] || [ ! -f "$DRM_DAEMON" ] || [ ! -x "$DRM_DAEMON" ]; then
    echo "GPU=msm requires the render node $DRM_RENDER_NODE and an absolute path to executable xnudrmd (configured as $DRM_DAEMON)" >&2
    exit 1
  fi
  DRM_ARGS=(--msm "$DRM_RENDER_NODE")
  if [[ ${MSM_SHMEM_WITHIN_SIZE:-0} == 1 ]]; then
    policy=/sys/kernel/mm/transparent_hugepage/shmem_enabled
    if ! grep -qw within_size "$policy"; then
      echo "MSM_SHMEM_WITHIN_SIZE requires kernel support for within_size" >&2
      exit 1
    fi
    DRM_UNIT_ARGS+=(--property RuntimeDirectory=xnudrmd-thp
      --property "ExecStartPre=/bin/bash \"$PWD/scripts/msm-shmem-policy.sh\" enable"
      --property "ExecStopPost=/bin/bash \"$PWD/scripts/msm-shmem-policy.sh\" restore")
  fi
  if [ -n "${DRM_FRAME_SOCKET:-}" ]; then
    DRM_FRAME_UID=${DRM_FRAME_UID:-$(id -u)}
    if [[ "$DRM_FRAME_SOCKET" != /* || ! "$DRM_FRAME_UID" =~ ^[0-9]+$ ]]; then
      echo "DRM_FRAME_SOCKET must be an absolute path and DRM_FRAME_UID must be a numeric Linux UID" >&2
      exit 1
    fi
    DRM_ARGS+=(--frames "$DRM_FRAME_SOCKET" --frame-uid "$DRM_FRAME_UID")
  fi
  if [ -n "${DRM_FRAME_SOCKET_LOWER:-}" ]; then
    if [[ -z "${DRM_FRAME_SOCKET:-}" || "$DRM_FRAME_SOCKET_LOWER" != /* || "$DRM_FRAME_SOCKET_LOWER" == "$DRM_FRAME_SOCKET" ]]; then
      echo "DRM_FRAME_SOCKET_LOWER requires a separate absolute path and an upper DRM_FRAME_SOCKET" >&2
      exit 1
    fi
    DRM_ARGS+=(--frames-lower "$DRM_FRAME_SOCKET_LOWER")
  fi
fi

release=$(uname -r)
if [[ ! "$CPUS" =~ ^([1-9]|1[0-6])$ || ! "$CPU_BASE" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
  echo "CPUS must be 1–16 and CPU_BASE must be a nonnegative Linux CPU number" >&2
  exit 1
fi
NCPU=$(nproc --all)
CPU_PARAMS=(cpus="$CPUS")
if (( CPU_BASE > 0 )); then
  if (( CPU_BASE + CPUS > NCPU )); then
    echo "CPU_BASE=$CPU_BASE and CPUS=$CPUS exceed the $NCPU host CPUs" >&2
    exit 1
  fi
  for ((cpu = CPU_BASE; cpu < CPU_BASE + CPUS; cpu++)); do
    if [ "$(cat "/sys/devices/system/cpu/cpu$cpu/online" 2>/dev/null)" != 1 ]; then
      echo "Linux CPU $cpu is unavailable" >&2
      exit 1
    fi
  done
  CPU_PARAMS+=(cpu_base="$CPU_BASE")
fi
K=/lib/modules/$release/build
FKI_OBJ=fki-ko/fki.ko
XNU_OBJ=xnu-ko/xnu.ko
if [ -n "${MODULE_DIR:-}" ]; then
  FKI_OBJ=$MODULE_DIR/fki.ko
  XNU_OBJ=$MODULE_DIR/xnu.ko
  for obj in "$FKI_OBJ" "$XNU_OBJ"; do
    vermagic=$(modinfo -F vermagic "$obj") || exit 1
    if [ "${vermagic%% *}" != "$release" ]; then
      echo "$obj was built for ${vermagic%% *}; running kernel is $release" >&2
      exit 1
    fi
  done
  if (( CPU_BASE > 0 )) && ! modinfo -p "$XNU_OBJ" | grep -E '^cpu_base:' >/dev/null; then
    echo "$XNU_OBJ does not support CPU_BASE" >&2
    exit 1
  fi
elif [ ! -f "$K/Makefile" ]; then
  echo "No kernel build tree at $K; set MODULE_DIR to modules built for $release" >&2
  exit 1
fi

case "$FKI_MEMORY" in
  carve)
    CARVE=("carve_base=$(cat /sys/module/fki/parameters/carve_base 2>/dev/null || echo 0x200000000)"
           "carve_mb=$(cat /sys/module/fki/parameters/carve_mb 2>/dev/null || echo 8156)")
    ;;
  cma)
    # The guest's contiguous allocation also holds the collection and boot data.
    cma_kib=$(awk '/^CmaTotal:/ {print $2}' /proc/meminfo)
    if [[ ! "$RAM_MB" =~ ^[1-9][0-9]{0,5}$ ]] ||
       (( ${cma_kib:-0} < (RAM_MB + 512) * 1024 )); then
      echo "CMA is ${cma_kib:-0} KiB; need RAM_MB plus 512 MiB for the collection and boot data. Select the XNU boot entry." >&2
      exit 1
    fi
    CARVE=(carve_base=0 carve_mb=0)
    ;;
  *) echo "FKI_MEMORY must be carve or cma" >&2; exit 1 ;;
esac
# An LV requires a pinned LVM identity and a manifest from the prepared image.
# Never fall through from an invalid or missing LV configuration to a raw device.
DISK_RUN=(insmod)
DISK_ARGS=("disk=$DISK")
if [[ -n ${GUEST_LV_UUID:-} || -n ${GUEST_DISK_IDENTITY:-} || -b $DISK ]]; then
  : "${GUEST_LV_UUID:?Set the UUID from lvs -o lv_uuid}" "${GUEST_DISK_IDENTITY:?Set the prepared guest identity JSON}"
  if [[ -n ${MODULE_DIR:-} ]] && ! modinfo -p "$XNU_OBJ" | grep '^disk_fd:' >/dev/null; then
    echo "$XNU_OBJ lacks guest LV support" >&2
    exit 1
  fi
  LV_ARGS=("$DISK" "$ROOT_UUID" "$BOOT_UUID" --lv-uuid "$GUEST_LV_UUID" --identity "$GUEST_DISK_IDENTITY")
  sudo python3 "$PWD/scripts/guest-lv.py" check "${LV_ARGS[@]}"
  DISK_RUN=(python3 "$PWD/scripts/guest-lv.py" run "${LV_ARGS[@]}" -- insmod)
  DISK_ARGS=()
elif [[ ! -f $DISK || ! -s $DISK ]]; then
  echo "Missing or empty regular guest disk: $DISK" >&2
  exit 1
fi
if [ "${1:-}" = --check ]; then
  for path in "/lib/firmware/$IMAGE" "/lib/firmware/$TRUSTCACHE"; do
    if [ ! -s "$path" ]; then echo "Missing or empty: $path" >&2; exit 1; fi
  done
  echo "Boot inputs ready for $release ($FKI_MEMORY, ${RAM_MB} MiB guest RAM)"
  exit 0
fi
if [ -d /sys/module/xnu ]; then
  echo "xnu.ko is loaded; use xnulinux-boot.sh stop before starting it again" >&2
  exit 1
fi

build() {	# a module; its compiler errors on failure
  local module_dir=$1 log
  shift
  if ! log=$(make -s -C "$K" M="$PWD/$module_dir" "$@" modules 2>&1); then
    printf '%s\n' "$log" >&2
    exit 1
  fi
}
if [ -z "${MODULE_DIR:-}" ]; then
  build fki-ko
  build xnu-ko "KBUILD_EXTRA_SYMBOLS=$PWD/fki-ko/Module.symvers"
fi
# XNU prints a lot (console lines, kprintf): to the ring buffer only (journalctl -k, scripts/vm-dmesg-shell.sh), not the
# VM console, where a CPU printing waits for the console with interrupts off
sudo dmesg -n "${CONLEVEL:-1}"
# fki has the hosted kernel's DRAM from its load at boot (scripts/vm-install-fki-service.sh): reload it only when it changed,
# with the same carve-out
loaded_src=$(cat /sys/module/fki/srcversion 2>/dev/null || true)
if [ -z "$loaded_src" ] || [ "$loaded_src" != "$(modinfo -F srcversion "$FKI_OBJ")" ] ||
   { [ "$FKI_MEMORY" = cma ] && [ "$(cat /sys/module/fki/parameters/carve_mb 2>/dev/null)" != 0 ]; }; then
  sudo systemctl stop xnudrmd 2>/dev/null || true	# it holds fki's /dev/xnu-hostcall
  sudo rmmod fki 2>/dev/null || true
  sudo insmod "$FKI_OBJ" "${CARVE[@]}" ${FKI_ARGS:-}
fi
if [ "$FKI_MEMORY" = carve ] && [ "$(cat /sys/module/fki/parameters/carve_mb 2>/dev/null)" = 0 ]; then
  echo "fki has no carve-out (scripts/vm-install-fki-service.sh): the allocation from CMA may fail" >&2
fi
if [ "$NETWORK" != off ]; then bash scripts/vm-net-up.sh "$NETWORK"; fi

# the hosted system's files on the host: console and input queues, the framebuffer xnu.ko writes, the keystore
: > "$CONSOLE_IN"; : > "$INPUT_IN"; : > "$FB_DUMP"
rm -f "$KEYSTORE"; truncate -s 1M "$KEYSTORE"	# fresh each boot, as the disk was made (persisting it: production.md)
# XNU's DRAM is one physically contiguous block (GBs, from CMA): free the page cache and compact first. Right after the VM
# boots the allocation can still fail with the area free (a page in the way not yet migratable): wait and try again,
# for up to three minutes.
# Keep Linux's device interrupts off the selected guest CPUs. A CPU running XNU's kernel holds Linux's interrupts
# until it next calls the host, so a disk completion routed there waits that long, and with several XNU CPUs one waiting
# for another's I/O can wait for good (as a hypervisor keeps device interrupts off its vCPUs' cores).
if [ "$NCPU" -gt "$CPUS" ]; then
  MASK=$(python3 -c "print(format(((1 << $NCPU) - 1) & ~(((1 << $CPUS) - 1) << $CPU_BASE), 'x'))")
  echo "$MASK" | sudo tee /proc/irq/default_smp_affinity >/dev/null 2>&1 || true
  for f in /proc/irq/*/smp_affinity; do echo "$MASK" | sudo tee "$f" >/dev/null 2>&1 || true; done
fi
# Start xnudrmd BEFORE insmod xnu.ko and wait until it has opened /dev/xnu-hostcall and is serving:
# fast-booting guests (e.g. 16K pages) can open XnuDrm within ~4-5 s of insmod; restarting xnudrmd after
# insmod kills live DRM/Venus clients out from under WindowServer. Never restart xnudrmd while XNU runs.
sudo systemctl stop xnudrmd 2>/dev/null || true
sudo systemctl reset-failed xnudrmd 2>/dev/null || true
if [ "$GPU" = msm ] || { [ "$GPU" != off ] && [ -e "$DRM_RENDER_NODE" ]; }; then
  DRM_READY_MESSAGE="xnudrmd: serving $DRM_RENDER_NODE"
  if [ "$GPU" = msm ]; then
    DRM_READY_MESSAGE="$DRM_READY_MESSAGE (msm)"
  else
    make -s -C gpu/xnu-drm >/dev/null
    DRM_DAEMON=$PWD/gpu/xnu-drm/xnudrmd
    DRM_ARGS=("$DRM_RENDER_NODE")
  fi
  sudo systemd-run -q --unit xnudrmd --collect --service-type=exec "${DRM_UNIT_ARGS[@]}" "$DRM_DAEMON" "${DRM_ARGS[@]}"
  DRM_READY=0
  DRM_INV=$(systemctl show -p InvocationID --value xnudrmd 2>/dev/null || true)
  for _ in $(seq 1 100); do
    if [ -n "$DRM_INV" ] && sudo journalctl _SYSTEMD_INVOCATION_ID="$DRM_INV" -q --no-pager 2>/dev/null | grep -F "$DRM_READY_MESSAGE" >/dev/null; then
      DRM_READY=1; break
    fi
    DRM_STATE=$(systemctl show -p ActiveState --value xnudrmd 2>/dev/null || true)
    [ "$DRM_STATE" = active ] || [ "$DRM_STATE" = activating ] || break
    sleep 0.1
  done
  if [ "$DRM_READY" = 1 ]; then
    echo "gpu: xnudrmd ready on $DRM_RENDER_NODE (journalctl -u xnudrmd)"
  else
    sudo systemctl stop xnudrmd 2>/dev/null || true
    echo "gpu: xnudrmd did not become ready (journalctl -u xnudrmd)" >&2
    [ "$GPU" != msm ] || exit 1
    echo "gpu: continuing with GPU=off" >&2
  fi
fi
# mode=3: the kernel collection; the run lasts until the hosted system halts.
# insmod returns when the run ends: it runs detached, its output in /var/tmp/xnu-insmod.log.
START=$(date +%s)	# the run's log (--wait) starts here, so a failure while xnu.ko loads is in it
for try in 1 2 3 4 5 6 7 8 9; do
  sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; echo 1 | sudo tee /proc/sys/vm/compact_memory >/dev/null
  attempt_start=$(date +%s)
  sudo setsid --wait nohup "${DISK_RUN[@]}" "$XNU_OBJ" mode=3 "${CPU_PARAMS[@]}" ram_mb="$RAM_MB" image="$IMAGE" \
    trustcache="$TRUSTCACHE" "${DISK_ARGS[@]}" root_uuid="$ROOT_UUID" boot_uuid="$BOOT_UUID" preboot_uuid="$BOOT_UUID" \
    console_in="$CONSOLE_IN" input_in="$INPUT_IN" fb_dump="$FB_DUMP" keystore="$KEYSTORE" bootargs="\"$BOOTARGS\"" ${XNU_ARGS:-} \
    > /var/tmp/xnu-insmod.log 2>&1 < /dev/null &
  insmod_pid=$!
  sleep 5
  attempt_log=$(sudo journalctl -k -q --no-pager --since "@$attempt_start")
  if grep -aE "fki: carve-out .* (overlaps|is not all RAM)" <<< "$attempt_log" >&2; then
    sudo systemctl stop xnudrmd 2>/dev/null || true
    exit 1
  fi
  if ! grep -aq "contiguous allocation failed" <<< "$attempt_log"; then
    if kill -0 "$insmod_pid" 2>/dev/null; then break; fi
    if wait "$insmod_pid"; then break; fi
    cat /var/tmp/xnu-insmod.log >&2
    sudo systemctl stop xnudrmd 2>/dev/null || true
    exit 1
  fi
  if [ $try = 9 ]; then
    echo "no contiguous memory for XNU (CMA: $(grep CmaFree /proc/meminfo))" >&2
    sudo systemctl stop xnudrmd 2>/dev/null || true
    exit 1
  fi
  echo "no contiguous memory for XNU yet: trying again in 20 s"; sleep 20
done
echo "booting: console scripts/xnu-console.sh, screen tools/hosted/fb2png.py $FB_DUMP"
[ $WAIT = 1 ] || exit 0

# --wait: until the run ends (insmod returns), then keep its kernel log and say how it ended: 0 a halt or a stop asked for,
# 2 an XNU panic, 3 the run ended otherwise
collect() {	# the run's kernel log, kept; the status says how it ended
  local LOGDIR=/var/log/xnulinux LOG
  # insmod has returned but xnu.ko stays loaded after a run that ended by itself (a panic, a halt): unload it, or the
  # next start (systemd's restart after a panic) finds it and refuses
  if lsmod | grep -q '^xnu '; then sudo rmmod xnu || echo "xnu.ko did not unload" >&2; fi
  sudo systemctl stop xnudrmd 2>/dev/null || true
  sudo mkdir -p "$LOGDIR"
  LOG=$LOGDIR/run-$(date -d @"$START" +%Y%m%d-%H%M%S).log
  { cat /var/tmp/xnu-insmod.log; sudo journalctl -k -q -o short-monotonic --no-pager --since @"$START" | grep -a "fki:"; } |
    sudo tee "$LOG" >/dev/null
  ls -1t "$LOGDIR"/run-*.log | tail -n +21 | xargs -r sudo rm -f	# the last 20 runs
  if grep -aq "XNU panic" "$LOG"; then echo "the hosted system panicked: $LOG" >&2; return 2; fi
  if [ "${1:-}" = stopped ] || grep -aq "run stopped by the host" "$LOG"; then echo "the hosted system stopped: $LOG"; return 0; fi
  echo "the run ended: $LOG" >&2; return 3
}
# systemctl stop: ExecStop (xnulinux-boot.sh stop) ends the run, then systemd sends this script SIGTERM
trap 'while xnu_loading; do sleep 1; done; collect stopped; exit $?' TERM
while xnu_loading; do sleep 2 & wait $!; done
collect; exit $?
