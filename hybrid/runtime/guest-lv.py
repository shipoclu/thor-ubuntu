#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Pin a named LVM guest disk and validate it against its prepared Apple image."""
import argparse
import array
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
import uuid
import zlib

SECTOR = 512
APPLE_TYPES = {
    '69646961-6700-11aa-aa11-00306543ecac',  # Apple Silicon iSC
    '7c3457ef-0000-11aa-aa11-00306543ecac',  # Main APFS physical store
    '52637672-7900-11aa-aa11-00306543ecac',  # Recovery
}
MAIN_APFS = '7c3457ef-0000-11aa-aa11-00306543ecac'


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def read(fd, size, offset):
    data = os.pread(fd, size, offset)
    check(len(data) == size, 'short read from guest disk')
    return data


def read_gpt(fd, lba, sectors):
    header = bytearray(read(fd, SECTOR, lba * SECTOR))
    check(header[:8] == b'EFI PART', 'no GPT header at expected boundary')
    version, size, checksum, reserved = struct.unpack_from('<IIII', header, 8)
    check(version == 65536 and size == 92 and reserved == 0, 'unsupported GPT header')
    struct.pack_into('<I', header, 16, 0)
    check(checksum == zlib.crc32(header[:size]), 'bad GPT header checksum')
    own, other, first, last = struct.unpack_from('<QQQQ', header, 24)
    table_lba, count, width, table_crc = struct.unpack_from('<QIII', header, 72)
    check(own == lba and other == sectors - lba, 'GPT header address mismatch')
    check(1 <= count <= 1024 and width == 128, 'unsupported GPT entry array')
    table_sectors = (count * width + SECTOR - 1) // SECTOR
    check(2 + table_sectors <= first <= last < sectors - 1 - table_sectors, 'invalid GPT usable range')
    check(table_lba == (2 if lba == 1 else sectors - 1 - table_sectors), 'incorrect GPT array address')
    entries = read(fd, count * width, table_lba * SECTOR)
    check(table_crc == zlib.crc32(entries), 'bad GPT array checksum')
    return (first, last, str(uuid.UUID(bytes_le=bytes(header[56:72]))), entries)


def disk_identity(fd, size):
    check(size > 67 * SECTOR and size % SECTOR == 0, 'guest size is not a whole 512-byte disk')
    sectors = size // SECTOR
    mbr = read(fd, SECTOR, 0)
    check(mbr[510:] == b'\x55\xaa' and mbr[450] == 0xee and not any(mbr[462:510]) and
          struct.unpack_from('<II', mbr, 454) == (1, min(sectors - 1, 0xffffffff)), 'not a protective MBR')
    first, last, guid, entries = read_gpt(fd, 1, sectors)
    check((first, last, guid, entries) == read_gpt(fd, sectors - 1, sectors), 'GPT copies disagree')
    check(uuid.UUID(guid).int, 'zero GPT identity')
    spans = []
    identities = set()
    types = set()
    container = None
    for i in range(0, len(entries), 128):
        e = entries[i:i + 128]
        if not any(e[:16]):
            continue
        kind = str(uuid.UUID(bytes_le=e[:16]))
        part = uuid.UUID(bytes_le=e[16:32])
        lo, hi = struct.unpack_from('<QQ', e, 32)
        check(first <= lo <= hi <= last and part.int and part not in identities, 'invalid GPT partition')
        spans.append((lo, hi))
        identities.add(part)
        types.add(kind)
        if kind == MAIN_APFS:
            check(container is None, 'ambiguous main APFS container')
            nx = read(fd, 88, lo * SECTOR)
            check(nx[32:36] == b'NXSB', 'main APFS partition has no NX superblock')
            container = str(uuid.UUID(bytes=nx[72:88]))
            check(uuid.UUID(container).int, 'missing APFS container identity')
    spans.sort()
    check(all(x[1] < y[0] for x, y in zip(spans, spans[1:])), 'overlapping GPT partitions')
    check(APPLE_TYPES <= types, 'guest disk lacks a required Apple partition')
    return dict(bytes=size, disk_guid=guid, partitions_sha256=hashlib.sha256(entries).hexdigest(),
                apfs_container=container)


def ioctl_number(fd, request, kind):
    value = array.array(kind, [0])
    fcntl.ioctl(fd, request, value, True)
    return value[0]


def lv_open(path, expected_id, writable):
    names = Path(path).parts
    check(len(names) == 4 and names[0:2] == ('/', 'dev') and
          all(re.fullmatch(r'[a-zA-Z0-9_+.][a-zA-Z0-9_+.\-]*', n) and n not in ('.', '..') for n in names[2:]),
          'use the explicit /dev/VG/LV name')
    check(re.fullmatch(r'[A-Za-z0-9]{6}(?:-[A-Za-z0-9]{4}){5}-[A-Za-z0-9]{6}', expected_id),
          'invalid LVM logical volume UUID')
    check(stat.S_ISBLK(os.stat(path).st_mode), 'named LV is not a block device')
    fd = os.open(path, (os.O_RDWR if writable else os.O_RDONLY) | os.O_EXCL | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        check(stat.S_ISBLK(st.st_mode), 'opened target is not a block device')
        node = Path('/sys/dev/block') / f'{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}'
        dm = node / 'dm'
        name = '-'.join(s.replace('-', '--') for s in names[2:])
        check(dm.is_dir() and (dm / 'name').read_text().strip() == name, 'not the named device-mapper LV')
        identity = (dm / 'uuid').read_text().strip()
        check(re.fullmatch(r'LVM-[a-zA-Z0-9]{64}', identity) and
              identity[36:] == expected_id.replace('-', ''), 'LVM UUID mismatch')
        check((dm / 'suspended').read_text().strip() == '0' and (node / 'ro').read_text().strip() == '0',
              'LV is suspended or read-only')
        check(not any((node / 'holders').iterdir()), 'LV has active holders')
        check(ioctl_number(fd, 0x1268, 'I') == SECTOR, 'LV does not use 512-byte logical sectors')
        return fd
    except BaseException:
        os.close(fd)
        raise


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('action', choices=('seed', 'check', 'run'))
    p.add_argument('disk')
    p.add_argument('root_uuid', type=uuid.UUID)
    p.add_argument('boot_uuid', type=uuid.UUID)
    p.add_argument('--lv-uuid')
    p.add_argument('--identity', type=Path)
    args, command = p.parse_known_args()
    check(args.root_uuid.int and args.boot_uuid.int, 'missing system or volume group UUID')
    boot_ids = dict(root_uuid=str(args.root_uuid), boot_uuid=str(args.boot_uuid))
    if args.action == 'seed':
        check(not command and not args.lv_uuid and not args.identity, 'unexpected seed argument')
        with open(args.disk, 'rb') as seed:
            st = os.fstat(seed.fileno())
            check(stat.S_ISREG(st.st_mode), 'seed must be a prepared regular image')
            print(json.dumps(dict(version=1, **boot_ids, **disk_identity(seed.fileno(), st.st_size)), sort_keys=True))
        return
    check(args.identity and args.lv_uuid, 'LV UUID and prepared guest identity are required')
    expected = json.loads(args.identity.read_text())
    check(isinstance(expected, dict), 'invalid guest identity manifest')
    check(expected.get('version') == 1 and all(expected.get(k) == v for k, v in boot_ids.items()),
          'System UUID or boot volume group differs from the prepared seed')
    size = expected.get('bytes')
    check(type(size) is int and 0 < size <= (1 << 63) - 1, 'invalid guest capacity')
    fd = lv_open(args.disk, args.lv_uuid, args.action == 'run')
    try:
        check(ioctl_number(fd, 0x80081272, 'Q') >= size, 'LV is smaller than the complete guest disk')
        check(expected == dict(version=1, **boot_ids, **disk_identity(fd, size)), 'guest disk identity differs from seed')
        if args.action == 'run':
            check(len(command) >= 3 and command[0] == '--' and Path(command[1]).name == 'insmod', 'expected -- insmod MODULE ...')
            check(not any(v.split('=')[0] in ('disk', 'disk_fd', 'disk_bytes') for v in command[2:]), 'duplicate disk argument')
            os.set_inheritable(fd, True)
            os.execvp(command[1], [*command[1:], f'disk_fd={fd}', f'disk_bytes={size}'])
        check(not command, 'unexpected check argument')
        print(f'Validated guest LV {args.disk}, {size} guest bytes')
    finally:
        os.close(fd)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(f'guest-lv: {error}')
