#!/usr/bin/env python3
"""Test the compact Ubuntu root, manual growth and thin rollback on a writable QEMU overlay."""

from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time

image = Path(sys.argv[1]).resolve(strict=True)
if image.stat().st_size != 64 * 1024**3:
    raise SystemExit("Expected a compact 64 GiB image")
sd = image.parent / "rocknix-sd"
boot = sd / "thor-ubuntu-hybrid"
entry = sd / "loader/entries/linux-thor-ubuntu-hybrid.conf"
root_uuid = re.search(r"\broot=UUID=([0-9a-f-]+)", entry.read_text())[1]
success = "THOR_HYBRID_QEMU_OK"
checks = """
test "$(findmnt -no UUID /)" = {root_uuid}
test "$(blockdev --getsize64 /dev/vda2)" -lt 68719476736
test -x /usr/sbin/gdm3
test -f /etc/systemd/system/display-manager.service
test -x /usr/local/sbin/thor-expand-usb
recovery=/opt/xnulinux/thor-host-dual-restore
test -x "$recovery/display-layout"
test -x "$recovery/thor-multitouch"
test -f /etc/systemd/system/xnulinux-thor-multitouch.service
grep -Fq 'xnu_multitouch=1' "$recovery/dual-lvm1.conf"
test -s "$recovery/touch-lab.zip"
for script in launch guest-ready guest-session.sh; do bash -n "$recovery/$script"; done
grep -Fq 'gui "$layout" && gui "$router" --arrange' "$recovery/guest-session.sh"
grep -Fxq 'touch "$view/upper-legacy-input"' "$recovery/launch"
/usr/lib/systemd/systemd-udevd --daemon
udevadm trigger --subsystem-match=block
udevadm settle
thor-expand-usb --fixture-root / --check-only
thor-expand-usb --fixture-root /
test "$(blockdev --getsize64 /dev/vda2)" -gt 68719476736
thor-expand-usb --fixture-root /
lvchange -ay thorhybrid/macos
. /etc/xnulinux/hybrid-macos.conf
. /opt/xnulinux/thor-host-dual-restore/dual-lvm1.conf
helper=/opt/xnulinux/thor-dual-2149246143a8b58f206430fd664955e8cf12d533624be441f51de2d12b9dbbe2/scripts/guest-lv.py
python3 "$helper" check "$DISK" "$ROOT_UUID" "$BOOT_UUID" --identity "$GUEST_DISK_IDENTITY" --lv-uuid "$GUEST_LV_UUID"
thor-macos-snapshot take qemu-check
thor-macos-snapshot restore qemu-check
python3 "$helper" check "$DISK" "$ROOT_UUID" "$BOOT_UUID" --identity "$GUEST_DISK_IDENTITY" --lv-uuid "$GUEST_LV_UUID"
lvs -o lv_name,lv_size,segtype,data_percent,metadata_percent thorhybrid
echo {success}
""".format(root_uuid=root_uuid, success=success)
log = image.parent / "qemu-test.log"
with tempfile.TemporaryDirectory(prefix="thor-hybrid-test-") as directory:
    overlay = Path(directory) / "hybrid.qcow2"
    subprocess.run(
        ["qemu-img", "create", "-q", "-f", "qcow2", "-F", "raw", "-b", str(image), str(overlay), "80G"],
        check=True,
    )
    command = [
        "qemu-system-aarch64", "-machine", "virt,gic-version=3", "-accel", "hvf",
        "-cpu", "host", "-m", "3G", "-smp", "4", "-nodefaults", "-display", "none",
        "-serial", "none", "-monitor", "none", "-no-reboot",
        "-kernel", str(boot / "Image"), "-initrd", str(boot / "initrd.img"),
        "-append", f"console=hvc0 root=UUID={root_uuid} rootfstype=ext4 rootwait rw gpt init=/bin/sh cma=0 panic=-1",
        "-chardev", "stdio,id=guest,signal=off", "-device", "virtio-serial-device",
        "-device", "virtconsole,chardev=guest",
        "-drive", f"file={overlay},format=qcow2,if=none,id=hybrid", "-device", "virtio-blk-device,drive=hybrid",
    ]
    with log.open("wb") as console:
        vm = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=console, stderr=subprocess.STDOUT)
        try:
            sent = False
            for _ in range(240):
                contents = log.read_text(errors="replace")
                if f"\n{success}\n" in contents:
                    break
                if vm.poll() is not None or "\nTHOR_HYBRID_QEMU_FAILED\n" in contents:
                    raise RuntimeError(f"QEMU validation failed. See {log}")
                if not sent and "can't access tty" in contents:
                    payload = checks.encode().hex()
                    cmd = (
                        f"printf '%s' {shlex.quote(payload)} | "
                        "python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read()))' "
                        "> /run/thor-hybrid-test.sh && "
                        "bash -ex /run/thor-hybrid-test.sh || echo THOR_HYBRID_QEMU_FAILED\n"
                    )
                    vm.stdin.write(cmd.encode())
                    vm.stdin.flush()
                    sent = True
                time.sleep(1)
            else:
                raise TimeoutError(f"QEMU validation timed out. See {log}")
        finally:
            if vm.poll() is None:
                vm.terminate()
                vm.wait(timeout=10)
image.with_name(image.name + ".verified").write_text(root_uuid + "\n")
print("Compact boot, manual GPT/PV expansion and guest rollback verified.")
