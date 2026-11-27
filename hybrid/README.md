# Thor Hybrid USB

The compact image is 64 GiB. OpenABL on the ROCKNIX microSD loads the Thor
kernel and initramfs. It then boots the cloned Ubuntu desktop on
`thorhybrid/ubuntu`. The existing GNOME launcher uses
`/dev/thorhybrid/macos`, a thin LV with a clean macOS 27.2.1 Apple GPT and
APFS layout. The initial host LV is 16 GiB and the thin pool is 45 GiB.

Select **Ubuntu 26.04.1 (Thor Hybrid USB)** under the SD boot source. After
logging into Ubuntu, open **Start macOS** on the desktop. **Stop macOS**
shuts down the guest and closes both viewer windows. Press **Ctrl + Alt + Meta + Q**
to close both viewer windows while leaving macOS running. **Start macOS** opens
the viewer again if macOS is already running.

From a shell, the guest launcher is `/opt/xnulinux/thor-host-dual-restore/launch`
with either the `start` or `stop` argument.

## Expand the USB stick manually

Ubuntu boots from the compact layout. To use the remainder of a larger USB
stick, boot the **Thor Hybrid USB** entry, then run:

```sh
sudo thor-expand-usb --check-only
sudo thor-expand-usb
sudo vgs thorhybrid
```

The second command relocates the backup GPT and extends the final partition and
its PV. Added space remains free in the VG. For example, after confirming at
least 80 GiB is free, grow the thin pool by 80 GiB:

```sh
sudo lvextend -L +80G thorhybrid/guests
```

## Take and restore macOS checkpoints

Shut macOS down cleanly and ensure the XNU module has been unloaded. Use
`/opt/xnulinux/thor-host-dual-restore/launch stop` if the hosted module remains
loaded after guest shutdown.

```sh
sudo thor-macos-snapshot status
sudo thor-macos-snapshot take known-good
sudo thor-macos-snapshot restore known-good
```

Restoring replaces the current macOS disk contents with those of the selected
checkpoint and consumes that checkpoint. Use `status` to watch the thin pool's
data and metadata utilization. Keep free pool space available for guest writes
and snapshots.

## Local build inputs and first login

The image builder reads the prepared guest disk and `mac.conf` from
`THOR_GUEST_SEED_DIR` (default `guest-seed/` under the output directory).
Put the matching `fki.ko` and `xnu.ko` in `THOR_XNULINUX_MODULES` (default
`xnulinux-modules/` under the output directory). The Thor kernel artifacts
can be supplied with `THOR_KERNEL_ARTIFACTS`.

A fresh image uses `ubuntu` / `xnulinux` at the local console. The builder
discards saved Wi-Fi profiles, personal SSH files, and SSH host keys from
the imported Ubuntu root. Set up Wi-Fi and add your public SSH key after boot.
The imported root archive is a private build input.
