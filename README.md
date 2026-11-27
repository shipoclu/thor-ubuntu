# AYN Thor Ubuntu USB image

## Use at your own risk

I take no responsibility for how you use this software or for any damage it
causes, including breaking your system or erasing all your data.

The image combines Canonical's Ubuntu Base 26.04.1 LTS ARM64 root filesystem,
the `7.2.0-ayn-thor` kernel, and firmware from the Thor's running ROCKNIX
installation. It has systemd, NetworkManager, and OpenSSH and boots to a text
login. The working setup boots from the ROCKNIX microSD and mounts Ubuntu
from USB. Start with the [Linux kernel build](../thor-kernel/README.md) to
produce the kernel, DTB, and modules this image needs.

- [Canonical Ubuntu Base 26.04.1 ARM64](https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/)
- [OpenABL 1.2 boot options](https://github.com/OpenHandheldCollective/OpenABL/tree/v1.2#boot-methods)
- [Thor kernel build](../thor-kernel/README.md)

## Layout

| Partition | Contents |
| --- | --- |
| 256 MiB FAT32 EFI system partition | `Image`, `initrd.img`, `dtbs/qcs8550-ayn-thor.dtb`, and `loader/entries/ubuntu.conf` |
| ext4 root partition | Ubuntu ARM64, matching kernel modules, and board firmware |

The EFI partition contains a direct USB boot entry. On this Thor, OpenABL
reported that it could find no bootable USB image. Use the
[microSD boot entry](#boot-from-microsd-with-ubuntu-on-usb) for the tested
path. It uses the same EFI-stub kernel, DTB, and initramfs and passes the
USB ext4 filesystem UUID as `root=UUID=…`.
The initramfs includes the Thor ADSP firmware and remoteproc driver for
early board initialization. The Linux kernel has built-in USB mass storage,
xHCI, and ext4 support.

## Write the image to USB from macOS

Use a USB drive of at least 16 GB with 512-byte logical sectors. Writing the
image replaces its partition table and all existing data. Identify the
external USB drive by its size and model. Substitute its actual number for
`N`. Run these from this directory.

```sh
(cd out && shasum -a 256 -c SHA256SUMS)
diskutil list external physical
diskutil unmountDisk /dev/diskN
sudo dd if=out/ubuntu-26.04.1-ayn-thor-arm64.img of=/dev/rdiskN bs=4m
sync
diskutil verifyDisk /dev/diskN
```

Press Control-T for progress while macOS `dd` runs. The written partitions
occupy the first 8 GiB of the drive. If verification reports `-69661` because
the partition map is too small for the USB drive, relocate the backup GPT
before ejecting. This is a partition map repair and keeps the partition sizes.

```sh
brew install gptfdisk
diskutil unmountDisk /dev/diskN
sudo /opt/homebrew/bin/sgdisk --move-second-header /dev/diskN
diskutil verifyDisk /dev/diskN
```

Once verification passes, run `diskutil eject /dev/diskN`.

Plug the drive into the Thor after staging the microSD entry below. Hold Volume
Down while powering it on to open OpenABL. Set **Boot mode** to **Linux** and
**Boot source** to **SD card**. If prompted for a device model, select **AYN Thor**.

The default local console credentials are `ubuntu` / `xnulinux`. The image ships
without authorized SSH keys or saved Wi-Fi profiles. SSH password authentication
is disabled. Find the address with `ip -br addr`
on the console or in the DHCP leases.

```sh
ssh ubuntu@THOR_IP
uname -r
cat /etc/os-release
findmnt /
```

## Rebuild on this Mac

The loop device is attached to a temporary sparse file inside the Linux VM.
The builder partitions and formats that loop device, installs Ubuntu packages
in a chroot, builds its initramfs, checks both filesystems and GPT, then copies
the sparse image back to `out/`.

From the workspace root, start the Podman machine if needed and enter it.

```sh
podman machine start
podman machine ssh
```

Inside the VM, run the following. Move the previous image out of
`thor-ubuntu/out/` if rebuilding.

```bash
cd /Users/user/vcs/int/ayn-thor/xnu-on-thor
sudo modprobe loop
thor_podman=(sudo podman --root /var/tmp/ayn-thor-ubuntu-podman \
  --runroot /run/ayn-thor-ubuntu-podman --storage-driver vfs)
"${thor_podman[@]}" build -t localhost/ayn-thor-ubuntu-builder \
  -f thor-ubuntu/Containerfile thor-ubuntu/downloads
"${thor_podman[@]}" run --pull=never --privileged --rm \
  -v "$PWD/thor-ubuntu:/media-build" -v "$PWD/thor-kernel/artifacts:/kernel:ro" \
  localhost/ayn-thor-ubuntu-builder /media-build/build.sh /kernel
```

The local inputs are the Ubuntu archive and firmware snapshot in `downloads/`,
plus the existing kernel artifacts. A new build generates new filesystem UUIDs.

The image includes `lvm2` and `thin-provisioning-tools` for early LVM
activation. For an image using the separate LVM kernel, pass its artifact
directory and set `THOR_KERNEL_RELEASE=7.2.0-ayn-thor-lvm1` in the builder
environment. The module archive must contain that release. A fresh image
still has an ext4 root; this setting does not convert or partition any disk.

- Download `ubuntu-base-26.04.1-base-arm64.tar.gz` from the Canonical release
  directory above into `downloads/`. The build checks its pinned SHA-256.
- Use `downloads/thor-firmware.tar.gz` from the matching ROCKNIX installation.
  The snapshot contains `ath12k/`, `qca/`, `qcom/`, and `rtl_nic/`. Archive
  paths are relative to the firmware directory, for example
  `qcom/sm8550/ayn/thor/adsp.mbn` and `qcom/sm8550/ayn/thor/adsp_dtb.mbn`.
  The builder installs the archive under `/usr/lib/firmware` and adds
  `wireless-regdb` from Ubuntu.
- Add your SSH public key from the local console after installation. First boot
  generates a unique SSH host key.

## Verification

The image passed GPT, FAT32, and ext4 checks. The kernel and initramfs
mounted the image from an emulated USB drive and reached the Ubuntu login
prompt in QEMU. NetworkManager and OpenSSH started. The physical Thor booted
through OpenABL with the microSD entry and USB root, and GNOME Wayland came
back after reboot.

## Boot from microSD with Ubuntu on USB

Use the files in `sd-boot/` alongside the existing ROCKNIX boot files.
OpenABL loads the kernel, initramfs, and
device tree from microSD. The kernel then finds the Ubuntu ext4 filesystem
on the USB drive by its UUID.

With the Thor off, mount the ROCKNIX microSD's FAT boot volume on the Mac.
Check the actual mount path and substitute it for `/Volumes/ROCKNIX`
if needed. Run these commands from this directory.

```sh
boot=/Volumes/ROCKNIX
test -f "$boot/loader/entries/rocknix.conf" &&
test ! -e "$boot/thor-ubuntu" &&
test ! -e "$boot/loader/entries/linux-thor-ubuntu.conf" &&
cp -R sd-boot/thor-ubuntu "$boot/" &&
cp sd-boot/loader/entries/linux-thor-ubuntu.conf "$boot/loader/entries/"
```

For a newly built image, use its own boot files and root UUID instead of
the original image's copies. Mount the USB FAT partition and the ROCKNIX
SD partition on the Mac, and adjust the mount paths below if needed.

```sh
esp=/Volumes/THORBOOT
boot=/Volumes/ROCKNIX
options=$(sed -n 's/^options //p' "$esp/loader/entries/ubuntu.conf")
test -f "$boot/loader/entries/rocknix.conf" &&
test ! -e "$boot/thor-ubuntu" &&
test ! -e "$boot/loader/entries/linux-thor-ubuntu.conf" &&
test -n "$options" &&
mkdir "$boot/thor-ubuntu" &&
cp "$esp/Image" "$esp/initrd.img" "$esp/dtbs/qcs8550-ayn-thor.dtb" "$boot/thor-ubuntu/" &&
{
  sed '/^options /d' sd-boot/loader/entries/linux-thor-ubuntu.conf
  printf 'options %s\n' "$options"
} > "$boot/loader/entries/linux-thor-ubuntu.conf"
```

OpenABL reads the copies on microSD. A kernel or initramfs update on
Ubuntu takes effect after you update those copies.

The optional `Ubuntu 26.04.1 (XNU LVM test, USB root)` menu entry uses
the separately staged `7.2.0-ayn-thor-lvm1` kernel and initramfs in
`/thor-ubuntu-lvm1/`; the normal Ubuntu and ROCKNIX entries are unchanged.
Select it explicitly in OpenABL to test device mapper. On that release,
select the matching XNU modules with
`XNULINUX_CONFIG=/etc/xnulinux-lvm1.conf` when launching xnulinux. The
existing `/etc/xnulinux.conf` remains available for the original kernel.
Building and staging the entry does not itself prove a physical boot.

Eject the card, put it back in the Thor, and connect the Ubuntu USB drive.
In OpenABL set **Boot source** to **SD card**. Open **Boot entries** and
select **Ubuntu 26.04.1 (USB root)**. The ROCKNIX entry is still available
from the same menu.

## Get Ubuntu online and expand the root filesystem

Sign in locally as `ubuntu` with the default password `xnulinux`. Use SSH
after joining a network and adding your public key. Use the console or a DHCP lease to find the address if
`thor-ubuntu.local` fails to resolve.

```sh
nmcli device status
nmcli device wifi list --rescan yes
nmcli --ask device wifi connect 'YOUR_SSID'
ip -br addr
```

For a saved Wi-Fi profile, use `nmcli --ask connection up 'PROFILE'`. If the
Thor only shows loopback, check whether Linux sees a Wi-Fi or Ethernet
interface before trying to share a connection. This install used Wi-Fi for
SSH and the macOS uplink. The test Thor was also configured to allow
passwordless `sudo` for `ubuntu` so remote diagnostics could run without
prompting. To reproduce that optional setting, use
`sudo visudo -f /etc/sudoers.d/99-ubuntu-nopasswd` and enter
`ubuntu ALL=(ALL:ALL) NOPASSWD: ALL`.

The generated USB image occupies 8 GiB. The working setup expanded the ext4
root partition across the rest of the USB drive before transferring
`mac.img`. Identify the device with `findmnt /` and `lsblk -f`, and
confirm that partition 2 is `THORUBUNTU` on the external USB. With the
backup GPT already at the end of the disk, use the following on Ubuntu.
Replace the example device names with the ones you verified.

```sh
sudo apt-get install cloud-guest-utils
sudo growpart /dev/sdX 2
sudo resize2fs /dev/sdX2
df -h /
```

## Set up the GNOME Wayland desktop

The base image uses `multi-user.target`. Install Ubuntu's GNOME desktop with
GDM and set the default to the graphical target.

```sh
sudo apt-get install ubuntu-desktop-minimal
sudo systemctl set-default graphical.target
sudo systemctl start gdm3
```

The working GDM configuration uses the packaged Wayland defaults in
`/etc/gdm3/custom.conf`. In **Settings → Displays**, use this arrangement
at 60 Hz. Positions are in GNOME logical pixels.

| Panel | Connector | Mode | Scale | Position |
| --- | --- | --- | --- | --- |
| Top, primary | `DSI-2` | 1920 × 1080 | 200% | x=140, y=0 |
| Lower | `DSI-1` | 1240 × 1080 | 100% | x=0, y=540 |

GNOME saves the arrangement to `~/.config/monitors.xml`. On this version of
GDM, the greeter reads `/var/lib/gdm3/seat0/config/monitors.xml`.
Once GDM has created its config directory, copy the user arrangement
with that directory's numeric owner and group.

```sh
gdm_config=/var/lib/gdm3/seat0/config
sudo test -d "$gdm_config" &&
sudo install -m 0644 \
  -o "$(sudo stat -c %u "$gdm_config")" \
  -g "$(sudo stat -c %g "$gdm_config")" \
  "$HOME/.config/monitors.xml" "$gdm_config/monitors.xml"
```

If starting GNOME results in a black screen with a cursor, move the
user's saved monitor XML aside, restart GDM, and restore a tested layout.
Restarting GDM ends the desktop session.

Use the following rules in `/etc/udev/rules.d/61-ayn-thor-touch.rules`. The
EVDEV resolutions let Mutter match each touchscreen to its panel, and the
calibration matrix rotates touches to match the displays. Reboot to apply
the rules and verify each touchscreen independently.

```udev
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="top_touchscreen", ENV{ID_PATH}=="platform-a90000.i2c", ENV{EVDEV_ABS_00}="::28", ENV{EVDEV_ABS_01}="::8", ENV{EVDEV_ABS_35}="::28", ENV{EVDEV_ABS_36}="::8", ENV{LIBINPUT_CALIBRATION_MATRIX}="0 -1 1 1 0 0", RUN{builtin}+="keyboard"
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="bottom_touchscreen", ENV{ID_PATH}=="platform-98c000.i2c", ENV{EVDEV_ABS_00}="::17", ENV{EVDEV_ABS_01}="::17", ENV{EVDEV_ABS_35}="::17", ENV{EVDEV_ABS_36}="::17", ENV{LIBINPUT_CALIBRATION_MATRIX}="0 -1 1 1 0 0", RUN{builtin}+="keyboard"
```

The optional [GNOME 50 extension](gnome/keyboard-on-bottom@ayn-thor/) sends
GNOME's on-screen keyboard to `DSI-1` in the logged-in session.
Install [the extension zip](gnome/thor-bottom-keyboard.zip) with
`gnome-extensions install`, sign out and back in, then use
`gnome-extensions enable keyboard-on-bottom@ayn-thor` and enable
**Screen Keyboard** in GNOME Accessibility settings. Both are disabled
on the currently verified setup.
Use **Super+Shift+Down** to move a window to the lower panel.

Continue with [the xnulinux deployment](../xnulinux/README.md#run-xnulinux-on-the-ayn-thor).

## Internal speakers on Ubuntu

The image builder installs the SM8550 Thor ALSA HiFi profile and the board’s
AW88166 firmware. On an existing image, copy the `audio/` directory to the
Thor. Run these commands from its parent directory in the Ubuntu user session.

```sh
sudo apt-get install alsa-ucm-conf alsa-utils
sudo bash audio/install.sh
alsaucm -c hw:AYNThor list _verbs
systemctl --user restart wireplumber.service
wpctl status -n
```

When WirePlumber finishes enumerating the card, the internal speaker node
is `alsa_output.platform-sound.HiFi__Speaker__sink`. The analog headphone
output and internal microphone are also enumerated. For an initial playback
test, use the speaker's numeric ID from `wpctl status -n` and select a low
desktop volume with `wpctl set-volume ID 15%`. The speaker route uses
MultiMedia1 through primary MI2S into the board's two AW88166 amplifiers.
The board firmware is `qcom/sm8550/ayn/thor/aw883xx_acf.bin`. Its verified
SHA-256 is `ecb5419011078e9178d25963ed788003c11c2c5b12cbcfaa8a98ce7eff3028af`.
During playback, `/proc/asound/card0/pcm0p/sub0/status` showed a running
hardware pointer and `hw_params` reported stereo S16_LE at 48 kHz.
The profile and lookup names come from the [ROCKNIX Thor UCM patch](https://github.com/ROCKNIX/distribution/blob/cefc14339a4ae18c02bb69888f27835e50664b60/projects/ROCKNIX/packages/audio/alsa-ucm-conf/patches/SM8550/0005_Add-AYN-Thor.patch).

For hosted macOS sound, install the Ubuntu receiver described in the
[guest audio guide](../xnulinux/tools/hosted/audio/README.md). For a fresh
macOS disk, build the HAL driver and pass its path to the image builder.
Run these commands on the Mac from the `xnulinux` directory, with the same
image inputs and output settings as your regular build.

```sh
audio_build=$(mktemp -d)
bash tools/hosted/audio/build-driver.sh "$audio_build/ThorAudio.driver"
GPU="$PWD/gpu/xnu-cpu-metal/dist/thor/XnuCpuMetal.bundle" \
  THOR_AUDIO_DRIVER="$audio_build/ThorAudio.driver" bash scripts/mk-macvm-disk.sh
```

## Adreno in the normal Ubuntu desktop

Boot the XNU test entry from the ROCKNIX microSD with Ubuntu on USB.
The Thor's installed GNOME test profile starts the MSM bridge before the
guest. The profile uses four guest cores and 5 GiB of RAM. It runs the
guest at 1920 × 1080 with 16 KiB VM pages. Run these commands as
`ubuntu` on the Thor when the guest is stopped:

```sh
export XNULINUX_CONFIG=/etc/xnulinux-thor-metal.conf
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh --check
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh
```

Use the same launcher with `stop` to sync the guest disk and release
the bridge. The GNOME test uses the existing fullscreen viewer on
`DSI-2`. Its raw framebuffer dump interval is 33 ms.

For a fresh deployment, install the checkout's `scripts/xnulinux-boot.sh`
as `/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh` on Ubuntu, with
mode `0755`. The accelerated launcher on the test device is a copy of that
script. The selected `XNULINUX_CONFIG` supplies its hardware settings.

To reproduce the profile on another installation, build the kernel
collection with the repository's XNU patches, including
`0006-linux64-drm-pager-cache.patch`, and its matching XnuDrm kext.
Build the ARM64 Linux `xnudrmd` from the same checkout. Build the
[Darwin Turnip driver](../xnulinux/gpu/turnip/README.md) and package
the universal Metal plugin from the patched bridge. On a fresh checkout, after
building both bridge and driver slices, run these commands from
`xnulinux/gpu/xnu-cpu-metal`:

```sh
mkdir -p dist/thor
TURNIP_DEFAULT=1 BUNDLE_OUT="$PWD/dist/thor/XnuCpuMetal.bundle" \
  bash scripts/build-bundle-universal.sh
```

The bundle builder requires a new output path. The image command above takes
that signed Thor bundle as its GPU input. The runtime family-cache patch is
included by the pinned source fetcher's numbered patch series.
In the Ubuntu profile set `GPU=msm`, `DRM_DAEMON` to the installed daemon,
`IMAGE` to the rebuilt collection relative to `/lib/firmware`, and
`XNU_ARGS="fb_width=1920 fb_height=1080 fb_dump_ms=33 vm16k=1"`.
On the tested Ubuntu kernel set `MSM_SHMEM_WITHIN_SIZE=1` and install
`scripts/msm-shmem-policy.sh` alongside the launcher. The service saves
the Linux host's shared-memory hugepage setting at startup and restores
it on stop. This option applies host-wide for the bridge's lifetime.

On the test guest, the original software bundle is saved at
`/Library/Application Support/XnuLinux-Thor-Trial/XnuCpuMetal.bundle`.
To restore it from a **root shell inside the macOS guest**, run:

```sh
trial='/Library/Application Support/XnuLinux-Thor-Trial'
test -f /Library/GPUBundles/XnuCpuMetal.bundle/Contents/Frameworks/libvulkan_freedreno.dylib &&
  test -d "$trial/XnuCpuMetal.bundle" &&
  test ! -e "$trial/XnuCpuMetal.bundle/Contents/Frameworks/libvulkan_freedreno.dylib" &&
  "$trial/swap" && sync
```

Stop the guest from Ubuntu, then start its ordinary software profile.
The swap exchanges the two bundle directories atomically on guest APFS.

### Native frames in GNOME on the test handheld

The regular Ubuntu desktop can present a 1920 × 1080 guest DMA-BUF on
`DSI-2` and fall back to a raw frame during startup. At the upper
panel's GNOME scale of 2 the fullscreen GTK surface reports 960 × 540
logical units. Select the connector by name even when both panels are on.

On the configured Thor, start the guest from the `ubuntu` account:

```sh
export XNULINUX_CONFIG=/etc/xnulinux-thor-fast.conf
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh --check
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh
systemctl --user start xnulinux-view-thor.service
```

To reproduce the settings, use the MSM setup above, the matching Turnip
bundle and Linux daemon, and install `python3-gi-cairo`. Set
`DRM_FRAME_SOCKET=/run/xnulinux-thor-frames.sock` and `DRM_FRAME_UID` to
the viewer user's UID. Add `xnu_native_frames=1 droidvm-display-hz=60
xnu_scanout_shared_readback=1` to the existing guest boot arguments.
Set `fb_dump_ms=100` in `XNU_ARGS` for a 10 Hz raw framebuffer file. The
tested fast profile also sets `xnu_raw_refresh_ms=100` in `BOOTARGS` to
space out repeated reads of the current surface. Each new desktop swap
still requests a fallback copy. Native delivery is driven by completed
guest frames. The viewer's service command is:

```sh
~/.local/bin/xnu-view --monitor DSI-2 --frame-socket /run/xnulinux-thor-frames.sock --raw-fallback
```

The Thor fast profile also uses the XnuDisplay change on
`thor/swap-authority` (commit `dadd489`). Build that guest kernel
collection and set `xnu_scanout_swap_only=1` in its `BOOTARGS`.
On the provisioned Thor the collection is
`/lib/firmware/xnu/kc-thor-swap-authority-490a95c608a24610214c95e1a2bd9f3ad55576c49a1f485390e8704753ec43f2.bin`.
This makes a moving desktop wait for WindowServer to select the next
buffer. The last quiet refresh can still pick up a late write. Inside
macOS, `ioreg -r -c AppleParavirtDisplay -l | grep XNULINUXSwapOnly`
should report 1. This change is confined to the guest. The ROCKNIX boot
entry and Ubuntu kernel require no modification.

To restore the preceding configuration on this Thor, run
`sudo cp -p /etc/xnulinux-thor-fast.conf.before-swap-authority-ae028201 /etc/xnulinux-thor-fast.conf`.
The following guest launch uses the earlier collection and settings.

The tested four-buffer renderer and swap-authority kernel sources are
together on xnulinux branch `thor/top-display-release`. The hardware
profile pairs this renderer with `xnu_scanout_fourth_slot=1` in
`BOOTARGS`. WindowServer logs `fourth native scanout slot enabled`
when the additional immutable buffer is available. The accelerated
desktop remains 1920 × 1080 on DSI-2.

To return specifically to the corrected three-buffer configuration, run
the following command as root **inside macOS** while the four-buffer
bundle is installed:

```sh
bash '/Library/Application Support/XnuLinux-Thor-Rollbacks/three-slot-1065bfcb-c8d8ba93/restore-three-slot.sh'
```

Then run the following commands **on Ubuntu** to restore the matching
profile and relaunch the guest:

```sh
sudo cp -p /etc/xnulinux-thor-fast.conf.before-fourth-slot-d84a014d /etc/xnulinux-thor-fast.conf
export XNULINUX_CONFIG=/etc/xnulinux-thor-fast.conf
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh --check
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh stop
/opt/xnulinux/scripts/xnulinux-boot-thor-metal.sh
```

For a separate exact-damage trial add `xnu_scanout_compare_damage=1`.
The plugin compares completed scanout buffers when the compositor issues
full-screen operations. Producer-supplied scissor and blit damage works
without that switch. Set `xnu_native_frame_stats=1` to log cumulative
guest costs, and `XNULINUX_BENCH=1` on the viewer for per-frame import
timings. See [the measured results](../xnulinux/docs/production.md#damage-and-reusable-gpu-snapshots-on-the-thor).

To retain native-frame presentation across Ubuntu reboots, install
`gnome/presentation.conf` as
`~/.config/systemd/user/xnulinux-view-thor.service.d/presentation.conf`
and run `systemctl --user daemon-reload`. A missing frame producer leaves
the viewer able to display the raw framebuffer.
