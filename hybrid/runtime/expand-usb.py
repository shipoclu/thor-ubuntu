#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Grow the mounted Thor hybrid image's GPT partition and LVM physical volume."""
import argparse
import array
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import uuid
import zlib

SECTOR = 512
ENTRY_BYTES = 128 * 128
TABLE_SECTORS = ENTRY_BYTES // SECTOR
START = 2048
CONFIG_SECTORS = 128 * 2048
CONFIG_TYPE = uuid.UUID('ebd0a0a2-b9e5-4433-87c0-68b6b72699c7').bytes_le
LVM_TYPE = uuid.UUID('e6d6d379-f507-44c2-a23c-238f2a3df928').bytes_le


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(*args):
    return subprocess.check_output(args, text=True, env={**os.environ, 'LC_ALL': 'C'}).strip()


def devnum(number):
    return f'{os.major(number)}:{os.minor(number)}'


def device(node):
    path = Path('/dev') / node.name
    st = path.stat()
    require(stat.S_ISBLK(st.st_mode) and devnum(st.st_rdev) == (node / 'dev').read_text().strip(),
            f'device identity changed at {path}')
    return str(path)


def report(cmd, keys, part):
    # Limit every LVM command to the root LV's kernel-proven PV, including on
    # machines with another plugged-in copy of the shipping image.
    text = run(cmd, '--devices', part, '--reportformat', 'json', '--units', 'b', '--nosuffix',
               '-o', ','.join(keys))
    return json.loads(text)['report'][0][{'pvs': 'pv', 'lvs': 'lv'}[cmd]]


def pv_state(part, spec):
    rows = report('pvs', ['pv_uuid', 'vg_uuid', 'pv_count', 'pv_pe_count', 'vg_extent_size',
                          'pe_start', 'pv_mda_count'], part)
    require(len(rows) == 1, 'root PV is ambiguous')
    row = rows[0]
    require(row['pv_uuid'] == spec['pv_uuid'] and row['vg_uuid'] == spec['vg_uuid'] and
            int(row['pv_count']) == 1 and int(row['pv_mda_count']) == 1, 'unexpected PV/VG metadata')
    pe, extent, count = (int(row[key]) for key in ('pe_start', 'vg_extent_size', 'pv_pe_count'))
    require(pe > 0 and extent > 0 and count > 0, 'invalid PV extent geometry')
    return pe, extent, count


def pv_layout(spec):
    if 'config_partition_guid' in spec:
        return 2, START + CONFIG_SECTORS
    return 1, START


def root_devices(root, spec, fixture):
    root_stat = root.stat()
    node = (Path('/sys/dev/block') / devnum(root_stat.st_dev)).resolve(strict=True)
    require((node / 'dm' / 'uuid').read_text().strip() ==
            'LVM-' + spec['vg_uuid'].replace('-', '') + spec['root_lv_uuid'].replace('-', ''),
            'mounted root is not the manifest root LV')
    require(run('blkid', '-p', '-s', 'TYPE', '-o', 'value', device(node)) == 'ext4' and
            uuid.UUID(run('blkid', '-p', '-s', 'UUID', '-o', 'value', device(node))) ==
            uuid.UUID(spec['root_fs_uuid']), 'mounted ext4 identity differs from the manifest')
    slaves = list((node / 'slaves').iterdir())
    require(len(slaves) == 1, 'root LV is stacked or has multiple underlying devices')
    part = slaves[0].resolve(strict=True)
    number, start = pv_layout(spec)
    require(int((part / 'partition').read_text()) == number and
            int((part / 'start').read_text()) == start, 'root PV geometry differs from the manifest')
    disk = part.parent
    require(not (disk / 'partition').exists() and not list((disk / 'slaves').iterdir()) and
            (disk / 'ro').read_text().strip() == '0', 'disk is stacked or read-only')
    buses = {p.resolve().name for n in disk.parents for p in [n / 'subsystem'] if p.exists()}
    if fixture:
        virt_dt = Path('/proc/device-tree/compatible')
        qemu = ('virtio' in buses and virt_dt.exists() and b'linux,dummy-virt' in virt_dt.read_bytes().split(b'\0'))
        require((disk / 'loop' / 'backing_file').is_file() or qemu, 'fixture must use a loop disk or QEMU virt')
    else:
        require('usb' in buses, 'appliance root disk is not attached through USB')
    return part, disk


def read_exact(fd, count, offset):
    data = os.pread(fd, count, offset)
    require(len(data) == count, 'short GPT read')
    return data


def read_gpt(fd, pos, sectors, spec):
    header = read_exact(fd, SECTOR, pos * SECTOR)
    if header[:8] != b'EFI PART':
        return None
    revision, size, crc, reserved = struct.unpack_from('<IIII', header, 8)
    if size != 92 or crc != zlib.crc32(header[:16] + bytes(4) + header[20:92]):
        return None
    require(revision == 65536 and reserved == 0, 'unsupported GPT header')
    own, other, first, last = struct.unpack_from('<QQQQ', header, 24)
    end = other if pos == 1 else pos
    require(own == pos and (pos == 1 or other == 1) and end < sectors, 'shrunken disk or misplaced GPT')
    # Disk utilities can relocate GPT or change alignment padding. Accept a
    # usable range that encloses the shipping partitions without overlapping
    # either table. Partition positions and identities are verified below.
    require(end + 1 >= spec['image_bytes'] // SECTOR and
            2 + TABLE_SECTORS <= first <= START <= last <= end - TABLE_SECTORS - 1,
            f'invalid outer GPT usable bounds: first={first}, last={last}, backup={end}')
    require(uuid.UUID(bytes_le=header[56:72]) == uuid.UUID(spec['disk_guid']), 'outer disk GUID mismatch')
    table_pos, count, width, expected_crc = struct.unpack_from('<QIII', header, 72)
    require(count == 128 and width == 128 and table_pos == (2 if pos == 1 else pos - TABLE_SECTORS),
            'unsupported outer GPT table')
    entries = read_exact(fd, ENTRY_BYTES, table_pos * SECTOR)
    if zlib.crc32(entries) != expected_crc:
        return None
    number, pv_start = pv_layout(spec)
    if number == 2:
        require(entries[:16] == CONFIG_TYPE and
                uuid.UUID(bytes_le=entries[16:32]) == uuid.UUID(spec['config_partition_guid']) and
                struct.unpack_from('<QQ', entries, 32) == (START, pv_start - 1),
                'settings partition identity or geometry mismatch')
    offset = (number - 1) * 128
    start, stop = struct.unpack_from('<QQ', entries, offset + 32)
    require(entries[offset:offset+16] == LVM_TYPE and
            uuid.UUID(bytes_le=entries[offset+16:offset+32]) == uuid.UUID(spec['partition_guid']) and
            start == pv_start and start <= stop <= last and not any(entries[offset+128:]),
            'outer disk layout or LVM partition identity mismatch')
    return end, stop, header, entries


def normalized(entries, stop_offset):
    return entries[:stop_offset] + bytes(8) + entries[stop_offset+8:]


def new_header(source, end, primary, entries):
    h = bytearray(source)
    own, other, table = (1, end, 2) if primary else (end, 1, end - TABLE_SECTORS)
    struct.pack_into('<QQ', h, 24, own, other)
    struct.pack_into('<Q', h, 48, end - TABLE_SECTORS - 1)
    struct.pack_into('<Q', h, 72, table)
    struct.pack_into('<I', h, 88, zlib.crc32(entries))
    struct.pack_into('<I', h, 16, 0)
    struct.pack_into('<I', h, 16, zlib.crc32(h[:92]))
    return h


def write_sync(fd, offset, data):
    require(os.pwrite(fd, data, offset) == len(data), 'short GPT write')
    os.fsync(fd)


def grow(fd, sectors, spec, kernel_size, checkpoint, backup_boot_enabled, save_foreign_backup):
    end = sectors - 1
    number, pv_start = pv_layout(spec)
    stop_offset = (number - 1) * 128 + 40
    compact = spec['image_bytes'] // SECTOR - 1
    require(end >= compact, 'destination is smaller than the shipping image')
    mbr = read_exact(fd, SECTOR, 0)
    require(mbr[510:] == b'\x55\xaa' and mbr[450] == 0xee and
            struct.unpack_from('<I', mbr, 454)[0] == 1 and not any(mbr[462:510]), 'invalid protective MBR')
    primary = read_gpt(fd, 1, sectors, spec)
    old = None
    if primary and primary[0] != end:
        old = read_gpt(fd, primary[0], sectors, spec)
        if old:
            require(old[3] == primary[3], 'source GPT tables disagree')
    tail = read_exact(fd, SECTOR, end * SECTOR)
    foreign = (tail[:8] == b'EFI PART' and
               struct.unpack_from('<I', tail, 12)[0] == 92 and
               uuid.UUID(bytes_le=tail[56:72]) != uuid.UUID(spec['disk_guid']) and
               struct.unpack_from('<I', tail, 16)[0] == zlib.crc32(tail[:16] + bytes(4) + tail[20:92]))
    if foreign:
        # A compact flash leaves the old end of a larger stick untouched.
        # Only replace unrelated metadata when both shipping GPTs still agree.
        require(primary and old and primary[0] == compact and backup_boot_enabled,
                'foreign backup GPT requires matching compact GPTs and the gpt boot option')
        require(struct.unpack_from('<QII', tail, 72) == (end - TABLE_SECTORS, 128, 128),
                'foreign backup GPT has a nonstandard table location')
        save_foreign_backup(read_exact(fd, (TABLE_SECTORS + 1) * SECTOR,
                                       (end - TABLE_SECTORS) * SECTOR))
        backup = None
    else:
        backup = read_gpt(fd, end, sectors, spec)
    require(primary or backup, 'no usable primary or destination backup GPT')
    if primary and backup:
        require(normalized(primary[3], stop_offset) == normalized(backup[3], stop_offset) and
                (primary[0] < end and primary[1] <= backup[1] or primary[3] == backup[3]),
                'GPT copies disagree outside the growth transaction')
    _, stop, h, entries = primary or backup
    # The shipping sfdisk profile aligns the end of the LVM partition to MiB.
    if end > compact:
        stop = max(stop, ((end - TABLE_SECTORS) // START) * START - 1)
    require(stop - pv_start + 1 >= kernel_size and (not backup or stop >= backup[1]),
            'refusing partition shrink')
    new = bytearray(entries)
    struct.pack_into('<Q', new, stop_offset, stop)
    needs_gpt_write = any(not gpt or gpt[0] != end or gpt[3] != new for gpt in (primary, backup))
    require(not needs_gpt_write or backup_boot_enabled,
            "boot this appliance entry with the Linux 'gpt' option before resizing")
    # The new backup is durable before changing the old primary array. Thus
    # even a torn primary write leaves a complete, checksummed new layout.
    for copy, is_primary, stage in ((backup, False, 'backup'), (primary, True, 'primary')):
        header = new_header(h, end, is_primary, new)
        if not copy or copy[0] != end or copy[3] != new:
            table = 2 if is_primary else end - TABLE_SECTORS
            write_sync(fd, table * SECTOR, new)
            checkpoint(stage + '-table')
            write_sync(fd, (1 if is_primary else end) * SECTOR, header)
            checkpoint(stage + '-header')
    protective = min(end, 0xffffffff)
    if struct.unpack_from('<I', mbr, 458)[0] != protective:
        write_sync(fd, 458, struct.pack('<I', protective))
        checkpoint('pmbr')
    for pos in (1, end):
        verified = read_gpt(fd, pos, sectors, spec)
        require(verified and verified[0] == end and verified[3] == new, 'GPT verification failed')
    return stop - pv_start + 1


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--fixture-root', type=Path, help='loop-only alternate root mount, or / on QEMU virt')
    p.add_argument('--check-only', action='store_true', help='validate the mounted root and LVM without growing the disk')
    args = p.parse_args()
    root = (args.fixture_root or Path('/')).resolve(strict=True)
    fixture = args.fixture_root is not None
    require(os.geteuid() == 0, 'root required')
    lock = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    spec = json.loads((root / 'etc/xnulinux/appliance-pv.json').read_text())
    require(spec['version'] == 1 and type(spec['image_bytes']) is int and
            spec['image_bytes'] >= 16*1024*1024 and spec['image_bytes'] % SECTOR == 0, 'invalid shipping manifest')
    part, disk = root_devices(root, spec, fixture)
    part_path = device(part)
    pe, extent, old_count = pv_state(part_path, spec)
    lvs = report('lvs', ['lv_uuid', 'segtype', 'lv_size'], part_path)
    sizes = {row['lv_uuid']: int(row['lv_size']) for row in lvs}
    for key, segment in (('root_lv_uuid', 'linear'), ('guest_lv_uuid', 'thin')):
        require(any(row['lv_uuid'] == spec[key] and row['segtype'] == segment for row in lvs),
                f'unexpected {key}')
    require(spec['root_lv_uuid'] != spec['guest_lv_uuid'], 'root and guest cannot be the same LV')
    kernel_size = int((part / 'size').read_text())
    require(pe + extent * old_count <= kernel_size * SECTOR, 'existing PV extents exceed the current partition')
    if args.check_only:
        print(f'{part_path}: verified root and guest LV identities at the current size; growth skipped')
        return
    disk_path = device(disk)
    fd = os.open(disk_path, os.O_RDWR | os.O_CLOEXEC)
    require(devnum(os.fstat(fd).st_rdev) == (disk / 'dev').read_text().strip(), 'disk changed during discovery')
    size = array.array('Q', [0])
    fcntl.ioctl(fd, 0x80081272, size, True)
    require(int((disk / 'queue/logical_block_size').read_text()) == SECTOR and size[0] % SECTOR == 0,
            'outer disk requires 512-byte sectors')

    def checkpoint(name):
        if fixture and os.environ.get('XNULINUX_FIXTURE_INTERRUPT') == name:
            sys.exit(f'interrupted at {name}')

    def save_foreign_backup(data):
        digest = hashlib.sha256(data).hexdigest()
        path = root / 'var/lib/xnulinux' / f'previous-backup-gpt-{digest}.bin'
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if not path.exists():
            with path.open('xb') as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
        require(path.read_bytes() == data, 'saved backup GPT does not match the disk')
        os.sync()
        print(f'Archived previous backup GPT at {path}', flush=True)

    sectors = size[0] // SECTOR
    # Check LVM and the live kernel geometry before modifying any GPT sectors.
    # A flash onto smaller media must never truncate a previously larger PV.
    number, pv_start = pv_layout(spec)
    require(pv_start + kernel_size <= sectors, 'kernel partition exceeds available disk capacity')
    backup_boot_enabled = fixture or 'gpt' in Path('/proc/cmdline').read_text().split()
    part_sectors = grow(fd, sectors, spec, kernel_size, checkpoint, backup_boot_enabled, save_foreign_backup)
    if kernel_size != part_sectors:
        run('partx', '--update', '--nr', str(number), disk_path)
        checkpoint('kernel')
    require(int((part / 'size').read_text()) == part_sectors, 'kernel did not accept enlarged partition')
    wanted = (part_sectors * SECTOR - pe) // extent
    require(old_count <= wanted, 'refusing PV shrink')
    if old_count < wanted:
        run('pvresize', '--devices', part_path, part_path)
        checkpoint('pvresize')
    require(pv_state(part_path, spec) == (pe, extent, wanted), 'PV size verification failed')
    after = report('lvs', ['lv_uuid', 'lv_size'], part_path)
    require({r['lv_uuid']: int(r['lv_size']) for r in after} == sizes, 'LV identities or sizes changed')
    print(f'{disk_path}: verified both GPTs, {part_path} has {wanted} extents '
          f'({wanted - old_count} added); LV sizes preserved')


if __name__ == '__main__':
    try:
        main()
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'grow-appliance-pv: {error}')
