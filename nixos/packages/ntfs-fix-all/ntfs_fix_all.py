"""ntfs-fix-all: check and repair every NTFS data volume, with a rehearsal first.

For each NTFS volume in /etc/fstab (or the devices/mountpoints given on the
command line) that is mounted read-only or not mounted:

  1. Rehearsal, while the volume stays mounted read-only: a dm snapshot is put
     on top of a read-only loop device of the partition, and the whole repair
     (ntfsck -y, orphan extension record cleanup, verify with ntfsck -n,
     dirty-flag check) runs against the snapshot.  The real disk is not written.
  2. The MFT before and after the rehearsal is compared.  Files and
     directories whose MFT record the repair frees are the entries that will be
     discarded; they are listed with their full paths, together with every
     problem ntfsck reported.
  3. After the user types "yes": unmount (helping find the processes that keep
     the volume busy, including other mount namespaces such as Steam's
     pressure-vessel), run the same repair on the real partition, verify, and
     mount it again.

ntfsck v1.0 does not notice extension MFT records whose base record is gone
(seen on 2026-12-13 after an `ntfsck -y`); the driver later trips over them and
leaves the volume dirty again.  This tool scans for them itself and frees them.
"""

import argparse
import array
import bisect
import concurrent.futures
import datetime
import errno
import os
import re
import signal
import struct
import subprocess
import sys
import threading
import time
import traceback

NTFSCK = os.environ.get("NTFS_FIX_ALL_NTFSCK", "ntfsck")
NTFSFIX = os.environ.get("NTFS_FIX_ALL_NTFSFIX", "ntfsfix")

MASK48 = (1 << 48) - 1
F_IN_USE = 0x01
F_DIR = 0x02
F_BAD = 0x80  # not a FILE record (stored in our own flags array only)
ROOT_MFT = 5
FIRST_USER_MFT = 16

print_lock = threading.Lock()
children = set()
children_lock = threading.Lock()
aborting = threading.Event()


def run_tool(cmd):
    """Run ntfsck/ntfsfix in its own session (a terminal Ctrl+C must not kill a repair half way)."""
    if aborting.is_set():
        raise RuntimeError("已中断")
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, errors="replace", start_new_session=True)
    with children_lock:
        children.add(p)
    try:
        out = p.communicate()[0]
    finally:
        with children_lock:
            children.discard(p)
    return p.returncode, out


def kill_children():
    with children_lock:
        for p in children:
            p.terminate()


def say(msg="", prefix=None):
    with print_lock:
        if prefix:
            for line in str(msg).split("\n"):
                print(f"[{prefix}] {line}", flush=True)
        else:
            print(msg, flush=True)


def run(cmd, check=True, **kw):
    r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, **kw)
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} failed ({r.returncode}): {r.stderr.strip() or r.stdout.strip()}")
    return r


# --------------------------------------------------------------------------
# Raw MFT access
# --------------------------------------------------------------------------

def decode_runlist(buf, off, vcn):
    """Mapping pairs -> [(vcn, length, lcn or None)]."""
    runs = []
    lcn = 0
    while off < len(buf):
        h = buf[off]
        if h == 0:
            break
        ln, lo = h & 0x0F, h >> 4
        off += 1
        length = int.from_bytes(buf[off:off + ln], "little")
        off += ln
        if lo:
            lcn += int.from_bytes(buf[off:off + lo], "little", signed=True)
            runs.append((vcn, length, lcn))
        else:
            runs.append((vcn, length, None))
        off += lo
        vcn += length
    return runs


def apply_fixups(rec):
    """Apply the update sequence array in place; False on a torn record."""
    usa_ofs, usa_count = struct.unpack_from("<HH", rec, 4)
    if usa_count == 0 or usa_ofs + usa_count * 2 > len(rec):
        return False
    usn = rec[usa_ofs:usa_ofs + 2]
    for i in range(1, usa_count):
        end = i * 512 - 2
        if end + 2 > len(rec):
            break
        if rec[end:end + 2] != usn:
            return False
        rec[end:end + 2] = rec[usa_ofs + i * 2:usa_ofs + i * 2 + 2]
    return True


def iter_attrs(rec):
    """Yield (type, offset, length) for every attribute of a fixed-up record."""
    off = struct.unpack_from("<H", rec, 0x14)[0]
    used = min(struct.unpack_from("<I", rec, 0x18)[0], len(rec))
    while off + 8 <= used:
        atype, alen = struct.unpack_from("<II", rec, off)
        if atype == 0xFFFFFFFF or alen < 16 or off + alen > used:
            return
        yield atype, off, alen
        off += alen


def first_parent(rec):
    """Parent reference of the first non-DOS $FILE_NAME in a fixed-up record, or 0."""
    found = 0
    for atype, off, _ in iter_attrs(rec):
        if atype == 0x30 and not rec[off + 8]:
            v = off + struct.unpack_from("<H", rec, off + 0x14)[0]
            if v + 0x42 > len(rec):
                continue
            found = struct.unpack_from("<Q", rec, v)[0]
            if rec[v + 0x41] != 2:
                return found
    return found


class Unmapped(RuntimeError):
    pass


class MftScan:
    """Per-record summary of a whole $MFT."""

    def __init__(self, count):
        self.count = count
        self.flags = bytearray(count)
        self.seq = array.array("H", bytes(2 * count))
        self.base = array.array("Q", bytes(8 * count))
        self.parent = array.array("Q", bytes(8 * count))  # first $FILE_NAME's parent ref, 0 if unknown
        self.bitmap = b""

    def in_use(self, n):
        return n < self.count and self.flags[n] & F_IN_USE

    def allocated(self, n):
        """The $MFT bitmap says record n is in use (even if the record itself is unreadable)."""
        byte = n >> 3
        return byte < len(self.bitmap) and self.bitmap[byte] >> (n & 7) & 1


class Volume:
    """Read (and, for the orphan fix, patch) the MFT of an NTFS device or image."""

    def __init__(self, path, writable=False):
        self.path = path
        self.fd = os.open(path, os.O_RDWR if writable else os.O_RDONLY)
        bs = os.pread(self.fd, 512, 0)
        if bs[3:11] != b"NTFS    ":
            raise RuntimeError(f"{path}: not an NTFS boot sector")
        bps = struct.unpack_from("<H", bs, 0x0B)[0]
        spc = bs[0x0D]
        spc = 1 << (256 - spc) if spc > 0x80 else spc
        self.cluster = bps * spc
        mft_lcn = struct.unpack_from("<Q", bs, 0x30)[0]
        cpr = struct.unpack_from("<b", bs, 0x40)[0]
        self.rec_size = cpr * self.cluster if cpr > 0 else 1 << -cpr
        # Bootstrap: map $MFT from record 0, then follow its attribute list.
        self.mft_runs = [(0, max(1, self.rec_size // self.cluster), mft_lcn)]
        rec0 = self.read_record(0)
        if rec0 is None:
            raise RuntimeError(f"{path}: MFT record 0 is unreadable")
        data, bitmap = [], []
        self._collect(rec0, data, bitmap)
        self.mft_runs = sorted({r for ext in data for r in ext[1]})
        # A fragmented $MFT keeps its later extents in extension records, and an
        # extension record may itself lie in an extent that only another
        # extension record maps: read them in rounds until all are reachable.
        pending = [n for n in self.attr_list_refs(rec0, (0x80, 0xB0)) if n != 0]
        while pending:
            left = []
            for ext_no in pending:
                try:
                    rec = self.read_record(ext_no)
                except Unmapped:
                    left.append(ext_no)
                    continue
                if rec is None:
                    raise RuntimeError(f"{path}: $MFT extension record {ext_no} is unreadable")
                self._collect(rec, data, bitmap)
                self.mft_runs = sorted({r for ext in data for r in ext[1]})
            if len(left) == len(pending):
                raise RuntimeError(f"{path}: $MFT extension records {left} lie outside every known extent")
            pending = left
        self.mft_size = max(ext[0] for ext in data if ext[0] is not None)
        self.bmp_runs = sorted({r for ext in bitmap if ext[1] for r in ext[1]})
        self.bmp_resident = next((ext[2] for ext in bitmap if ext[2] is not None), None)
        self.records = self.mft_size // self.rec_size

    def close(self):
        os.close(self.fd)

    # -- low level --

    def _phys(self, runs, off):
        """Byte offset inside an attribute -> (device offset, bytes left in run)."""
        vcn, within = divmod(off, self.cluster)
        i = bisect.bisect_right(runs, (vcn, float("inf"))) - 1  # runs are sorted by vcn
        if i >= 0:
            rv, rl, lcn = runs[i]
            if rv <= vcn < rv + rl:
                left = (rv + rl - vcn) * self.cluster - within
                return (None if lcn is None else (lcn + vcn - rv) * self.cluster + within), left
        raise Unmapped(f"{self.path}: offset {off} not mapped")

    def _read(self, runs, off, size):
        out = bytearray()
        while size > 0:
            phys, left = self._phys(runs, off)
            n = min(size, left)
            out += bytes(n) if phys is None else os.pread(self.fd, n, phys)
            off += n
            size -= n
        return out

    def read_record(self, n):
        rec = self._read(self.mft_runs, n * self.rec_size, self.rec_size)
        if rec[:4] != b"FILE" or not apply_fixups(rec):
            return None
        return rec

    def _collect(self, rec, data, bitmap):
        for atype, off, alen in iter_attrs(rec):
            if atype not in (0x80, 0xB0) or rec[off + 9] != 0:  # unnamed only
                continue
            target = data if atype == 0x80 else bitmap
            if rec[off + 8]:  # non-resident
                lowest = struct.unpack_from("<q", rec, off + 0x10)[0]
                mp = struct.unpack_from("<H", rec, off + 0x20)[0]
                size = struct.unpack_from("<q", rec, off + 0x30)[0] if lowest == 0 else None
                runs = decode_runlist(rec[off:off + alen], mp, lowest)
                target.append((size, runs, None))
            else:
                vlen, voff = struct.unpack_from("<IH", rec, off + 0x10)
                target.append((vlen, [], bytes(rec[off + voff:off + voff + vlen])))

    def attr_list_refs(self, rec, types):
        """Records that the attribute list of rec names for attributes of the given types."""
        out = []
        for atype, off, alen in iter_attrs(rec):
            if atype != 0x20:
                continue
            if rec[off + 8]:
                mp = struct.unpack_from("<H", rec, off + 0x20)[0]
                size = struct.unpack_from("<q", rec, off + 0x30)[0]
                runs = decode_runlist(rec[off:off + alen], mp, 0)
                buf = self._read(runs, 0, size)
            else:
                vlen, voff = struct.unpack_from("<IH", rec, off + 0x10)
                buf = rec[off + voff:off + voff + vlen]
            p = 0
            while p + 0x20 <= len(buf):
                etype, elen = struct.unpack_from("<IH", buf, p)
                if elen == 0:
                    break
                ref = struct.unpack_from("<Q", buf, p + 0x10)[0] & MASK48
                if etype in types and ref not in out:
                    out.append(ref)
                p += elen
        return out

    # -- whole-MFT scan --

    def scan(self):
        s = MftScan(self.records)
        rs = self.rec_size
        chunk = max(rs, (8 << 20) // rs * rs)
        n = 0
        off = 0
        while n < self.records:
            size = min(chunk, (self.records - n) * rs)
            buf = self._read(self.mft_runs, off, size)
            for i in range(0, size, rs):
                if buf[i:i + 4] != b"FILE":
                    s.flags[n] = F_BAD
                else:
                    seq, _, _, flags = struct.unpack_from("<HHHH", buf, i + 0x10)
                    base = struct.unpack_from("<Q", buf, i + 0x20)[0]
                    s.flags[n] = flags & (F_IN_USE | F_DIR)
                    s.seq[n] = seq
                    s.base[n] = base
                    if flags & F_IN_USE and base == 0:
                        rec = bytearray(buf[i:i + rs])
                        if not apply_fixups(rec):
                            s.flags[n] |= F_BAD
                        else:
                            s.parent[n] = first_parent(rec)
                n += 1
            off += size
        if self.bmp_resident is not None:
            s.bitmap = self.bmp_resident
        elif self.bmp_runs:
            s.bitmap = bytes(self._read(self.bmp_runs, 0, (self.records + 7) // 8))
        return s

    def bitmap_bit(self, n):
        byte, bit = divmod(n, 8)
        if self.bmp_resident is not None:
            return bool(self.bmp_resident[byte] >> bit & 1) if byte < len(self.bmp_resident) else False
        return bool(self._read(self.bmp_runs, byte, 1)[0] >> bit & 1)

    # -- names --

    def file_names(self, n):
        """[(parent_mft, parent_seq, namespace, name)] from the $FILE_NAMEs of record n."""
        base = self.read_record(n)
        if base is None:
            return []
        recs = [base] + [r for r in (self.read_record(x) for x in self.attr_list_refs(base, (0x30,)) if x != n)
                         if r is not None and struct.unpack_from("<Q", r, 0x20)[0] & MASK48 == n]
        out = []
        for rec in recs:
            for atype, off, _ in iter_attrs(rec):
                if atype != 0x30 or rec[off + 8]:
                    continue
                v = off + struct.unpack_from("<H", rec, off + 0x14)[0]
                parent = struct.unpack_from("<Q", rec, v)[0]
                nlen, ns = rec[v + 0x40], rec[v + 0x41]
                name = rec[v + 0x42:v + 0x42 + nlen * 2].decode("utf-16-le", "replace")
                out.append((parent & MASK48, parent >> 48, ns, name))
        return out


class PathResolver:
    def __init__(self, vol, scan, prefix):
        self.vol, self.scan, self.prefix = vol, scan, prefix.rstrip("/")
        self.cache = {ROOT_MFT: ""}

    def path(self, n, depth=0):
        if n in self.cache:
            return self.cache[n]
        names = self.vol.file_names(n)
        if not names:
            p = f"<MFT #{n}，无文件名>"
        else:
            parent, pseq, _, name = min(names, key=lambda x: x[2] == 2)  # prefer non-DOS names
            if depth > 64:
                p = f"<…>/{name}"
            elif parent == ROOT_MFT:
                p = name
            elif not self.scan.in_use(parent) or self.scan.seq[parent] != pseq:
                p = f"<父目录 #{parent} 已不存在>/{name}"
            else:
                p = f"{self.path(parent, depth + 1)}/{name}"
        self.cache[n] = p
        return p

    def full(self, n):
        p = self.path(n)
        return p if p.startswith("<") else f"{self.prefix}/{p}"


def orphan_extensions(scan):
    """In-use extension records whose base record is gone or reused."""
    out = []
    for n in range(scan.count):
        if not scan.flags[n] & F_IN_USE or scan.base[n] == 0:
            continue
        b, bseq = scan.base[n] & MASK48, scan.base[n] >> 48
        if b >= scan.count or not scan.flags[b] & F_IN_USE or scan.seq[b] != bseq or scan.base[b] != 0:
            out.append(n)
    return out


def free_orphan_extensions(path, numbers, log):
    """Mark extension records free (flags 0, seq+1) and clear their $MFT bitmap bits.

    Only header fields inside the first 512 bytes are touched, so the update
    sequence array stays valid.  Each record is re-read and checked first.
    """
    vol = Volume(path, writable=True)
    try:
        scan_seq = {}
        for n in numbers:
            phys, left = vol._phys(vol.mft_runs, n * vol.rec_size)
            if phys is None or left < 512:
                raise RuntimeError(f"MFT #{n}: unexpected layout")
            sec = bytearray(os.pread(vol.fd, 512, phys))
            if sec[:4] != b"FILE":
                raise RuntimeError(f"MFT #{n}: no FILE signature")
            seq, _, _, flags = struct.unpack_from("<HHHH", sec, 0x10)
            base = struct.unpack_from("<Q", sec, 0x20)[0]
            if not flags & F_IN_USE or base == 0:
                raise RuntimeError(f"MFT #{n}: no longer an in-use extension record")
            new_seq = (seq + 1) & 0xFFFF or 1
            struct.pack_into("<H", sec, 0x10, new_seq)
            struct.pack_into("<H", sec, 0x16, 0)
            os.pwrite(vol.fd, bytes(sec), phys)
            scan_seq[n] = (seq, new_seq)
            bit = vol.bitmap_bit(n)
            if bit:
                byte = n // 8
                if vol.bmp_resident is not None:
                    raise RuntimeError("resident $MFT bitmap is not supported")
                bphys, _ = vol._phys(vol.bmp_runs, byte)
                b = bytearray(os.pread(vol.fd, 1, bphys))
                b[0] &= ~(1 << (n % 8)) & 0xFF
                os.pwrite(vol.fd, bytes(b), bphys)
            log.write(f"freed orphan extension MFT #{n}: base={base & MASK48}/{base >> 48} "
                      f"seq {seq}->{new_seq}, bitmap bit was {int(bit)}\n")
        os.fsync(vol.fd)
    finally:
        vol.close()


def lost_records(before, after):
    """Files that exist before (a base record, or a damaged record the bitmap
    still marks in use) and whose record is free or reused after."""
    out = []
    for n in range(FIRST_USER_MFT, min(before.count, after.count)):
        base_rec = before.flags[n] & F_IN_USE and before.base[n] == 0
        damaged = before.flags[n] & F_BAD and before.allocated(n)
        if not (base_rec or damaged):
            continue
        same = (after.flags[n] & F_IN_USE and not after.flags[n] & F_BAD and after.base[n] == 0
                and after.seq[n] == before.seq[n])
        if not same:
            out.append(n)
    return out


def moved_records(before, after):
    """Files that survive but end up in another directory (e.g. lost+found)."""
    out = []
    for n in range(FIRST_USER_MFT, min(before.count, after.count)):
        if (before.flags[n] & F_IN_USE and after.flags[n] & F_IN_USE and before.base[n] == 0
                and after.base[n] == 0 and before.seq[n] == after.seq[n]
                and before.parent[n] and after.parent[n] and before.parent[n] != after.parent[n]):
            out.append(n)
    return out


def names_by_walk(root, numbers, deadline):
    """{mft: path} for records found under a mounted volume (d_ino from readdir, no stat)."""
    want, out, stack = set(numbers), {}, [root]
    while stack and want and time.monotonic() < deadline:
        d = stack.pop()
        try:
            with os.scandir(d) as it:
                for e in it:
                    try:
                        ino = e.inode()
                        if ino in want:
                            out[ino] = e.path
                            want.discard(ino)
                        if e.is_dir(follow_symlinks=False):
                            stack.append(e.path)
                    except OSError:
                        continue
        except OSError:
            continue
    return out


# --------------------------------------------------------------------------
# ntfsck
# --------------------------------------------------------------------------

PROGRESS_RE = re.compile(r"\s*\d+\.\d+ percent completed")
SUMMARY_RE = re.compile(r"\(errors:(\d+), fixed:(\d+)\)")
INODE_RE = re.compile(r"(?:Inode|Directory|orphaned file|parent)\((\d+)")
REMOVED_RE = re.compile(r"Inode\((\d+):(.*)\): Index entry is corrupted, Remove it from parent\((\d+)\)")
ANSWER_RE = re.compile(r"\s*(?:Fix it\?)?\s*(?:Yes|No)$")
# Printed by every ntfsck -y run, also on a healthy volume.
ROUTINE = (
    re.compile(r"^Scan all mft entries and apply those lcn bitmap to disk$"),
    re.compile(r"^Reset logfile$"),
    re.compile(r"^lost\+found\(\d+\) created$"),
)


class Ntfsck:
    def __init__(self, rc, output):
        self.rc = rc
        self.output = output
        lines = []
        for raw in PROGRESS_RE.sub("", output).replace("\r", "\n").split("\n"):
            line = raw.strip()
            if not line or line.startswith("Parse #"):
                continue
            lines.append(line)
        self.lines = lines
        m = None
        for line in lines:
            m = SUMMARY_RE.search(line) or m
        self.errors, self.fixed = (int(m.group(1)), int(m.group(2))) if m else (None, None)
        self.problems = []
        for x in lines:
            x = ANSWER_RE.sub("", x)
            if x and not SUMMARY_RE.search(x) and not any(r.match(x) for r in ROUTINE):
                self.problems.append(x)

    @property
    def clean(self):
        return self.rc == 0 and self.errors == 0


def ntfsck(args, dev, log, label):
    t0 = time.monotonic()
    rc, out = run_tool([NTFSCK, *args, dev])
    log.write(f"\n===== {label}: ntfsck {' '.join(args)} {dev} -> {rc} "
              f"({time.monotonic() - t0:.0f}s)\n{out}\n")
    log.flush()
    return Ntfsck(rc, out)


def is_dirty(dev, log, label):
    r = ntfsck(["-C"], dev, log, label)
    if r.rc not in (0, 4):
        raise RuntimeError(f"ntfsck -C failed ({r.rc}): {' '.join(r.lines[-3:])}")
    return r.rc != 0


class RepairResult:
    def __init__(self):
        self.passes = []        # ntfsck -y results
        self.orphans = []       # freed orphan extension records
        self.ok = False
        self.message = ""


def repair(dev, log, label, progress):
    """The repair procedure, used both for the rehearsal and for the real disk."""
    res = RepairResult()
    for attempt in range(3):
        progress(f"ntfsck -y（第 {attempt + 1} 遍）")
        r = ntfsck(["-y"], dev, log, f"{label} repair {attempt + 1}")
        res.passes.append(r)
        if r.rc not in (0, 1):
            res.message = f"ntfsck -y 返回 {r.rc}：{' / '.join(r.lines[-3:])}"
            return res
        progress("扫描孤立的扩展 MFT 记录")
        vol = Volume(dev)
        try:
            orphans = orphan_extensions(vol.scan())
        finally:
            vol.close()
        if orphans:
            progress(f"释放 {len(orphans)} 个孤立扩展记录")
            free_orphan_extensions(dev, orphans, log)
            res.orphans += orphans
            continue  # let ntfsck reconcile, then scan again
        progress("ntfsck -n 复查")
        v = ntfsck(["-n"], dev, log, f"{label} verify {attempt + 1}")
        if v.clean:
            break
    else:
        res.message = "三遍 ntfsck -y 之后复查仍有错误"
        return res
    if is_dirty(dev, log, label):
        progress("dirty 标志还在，ntfsfix -d")
        rc, out = run_tool([NTFSFIX, "-d", dev])
        log.write(f"\n===== {label}: ntfsfix -d -> {rc}\n{out}\n")
        if is_dirty(dev, log, label):
            res.message = "清不掉 dirty 标志"
            return res
    res.ok = True
    return res


# --------------------------------------------------------------------------
# Devices, mounts, holders
# --------------------------------------------------------------------------

class Target:
    def __init__(self, dev, mountpoint, image=False):
        self.dev = dev
        self.mountpoint = mountpoint
        self.image = image
        self.name = os.path.basename(dev)
        self.label = mountpoint or dev
        self.state = ""
        self.mounted_rw = False
        self.mounted = False
        self.logpath = None
        self.rehearsal = None
        self.lost = []          # [(mft, path)]
        self.before = None      # MftScan of the volume before any repair
        self.lost_mft = set()   # what the MFT diff of the rehearsal freed
        self.moved = []         # [(mft, old path, new path)]
        self.problems = []      # [(line, [paths])]
        self.orphans_before = []
        self.dirty = False
        self.error = None
        self.unmounted = False


def fstab_ntfs():
    r = run(["findmnt", "--fstab", "--evaluate", "-rn", "-o", "SOURCE,TARGET,FSTYPE"], check=False)
    out = []
    for line in r.stdout.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[2] in ("ntfs", "ntfs3", "ntfs-3g"):
            out.append((unescape(parts[0]), unescape(parts[1])))
    return out


def unescape(s):
    return re.sub(r"\\x([0-9a-fA-F]{2})", lambda m: chr(int(m.group(1), 16)), s)


def resolve_targets(args):
    if args.image:
        return [Target(os.path.abspath(p), None, image=True) for p in args.targets]
    known = fstab_ntfs()
    if not args.targets:
        return [Target(os.path.realpath(dev), mp) for dev, mp in known]
    out = []
    for t in args.targets:
        hit = [(d, m) for d, m in known if os.path.realpath(d) == os.path.realpath(t) or m == t.rstrip("/")]
        if hit:
            out.append(Target(os.path.realpath(hit[0][0]), hit[0][1]))
        elif t.startswith("/dev/") and os.path.exists(t):
            out.append(Target(os.path.realpath(t), None))
        else:
            raise SystemExit(f"{t}: 不是 fstab 里的 NTFS 卷，也不是块设备")
    return out


def mount_state(dev):
    """(mounted_here, rw, target) for dev in our own mount namespace."""
    r = run(["findmnt", "-rn", "-S", dev, "-o", "TARGET,OPTIONS"], check=False)
    for line in r.stdout.splitlines():
        target, opts = line.split(" ", 1)
        return True, "rw" in opts.split(","), unescape(target)
    return False, False, None


def dev_numbers(dev):
    st = os.stat(dev)
    return f"{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}"


def device_claimed(dev):
    """True while any superblock (in any mount namespace) still holds the device."""
    try:
        fd = os.open(dev, os.O_RDONLY | os.O_EXCL)
    except OSError as e:
        if e.errno == errno.EBUSY:
            return True
        raise
    os.close(fd)
    return False


def comm(pid):
    try:
        with open(f"/proc/{pid}/comm") as f:
            return f.read().strip()
    except OSError:
        return "?"


def mountinfo(pid):
    """[(major:minor, root, mountpoint, optional fields)] of a process's mount namespace."""
    out = []
    with open(f"/proc/{pid}/mountinfo") as f:
        for line in f:
            pre = line.split(" - ", 1)[0].split()
            out.append((pre[2], unescape_octal(pre[3]), unescape_octal(pre[4]), pre[6:]))
    return out


def unescape_octal(s):
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), s)


def peer_groups(majmin):
    """Peer groups ("shared:N") of our own mounts of the device: umount propagates to their copies."""
    return {f[7:] for mm, _, _, opt in mountinfo("self") if mm == majmin for f in opt if f.startswith("shared:")}


def ns_holders(dev):
    """{mount ns: [pids]} of other mount namespaces whose mounts of dev will NOT go away with our umount.

    Copies that are slaves or peers of our mount (most systemd services with a
    private namespace) are unmounted by propagation and do not count.
    Mounts made inside the namespace (bind mounts, unshare -m, bwrap) do.
    """
    majmin = dev_numbers(dev)
    groups = peer_groups(majmin)
    my_ns = os.readlink("/proc/self/ns/mnt")
    out, checked = {}, {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            ns = os.readlink(f"/proc/{pid}/ns/mnt")
            if ns == my_ns:
                continue
            if ns not in checked:
                checked[ns] = any(
                    mm == majmin and not any(f.split(":", 1)[1] in groups for f in opt
                                             if f.startswith(("master:", "shared:")))
                    for mm, _, _, opt in mountinfo(pid))
            if checked[ns]:
                out.setdefault(ns, []).append(int(pid))
        except (OSError, IndexError):
            continue
    return out


def file_holders(dev):
    """{pid: what} of processes with a cwd, root, open file or mapping on dev."""
    rdev = os.stat(dev).st_rdev
    maj, mnr = os.major(rdev), os.minor(rdev)
    maps_dev = f"{maj:02x}:{mnr:02x}"
    me = os.getpid()
    out = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        if int(pid) == me:
            continue
        try:
            for link, what in (("cwd", "当前目录在盘上"), ("root", "根目录在盘上")):
                try:
                    if os.stat(f"/proc/{pid}/{link}").st_dev == rdev:
                        out[int(pid)] = what
                except OSError:
                    pass
            if int(pid) in out:
                continue
            for fd in os.listdir(f"/proc/{pid}/fd"):
                try:
                    if os.stat(f"/proc/{pid}/fd/{fd}").st_dev == rdev:
                        out[int(pid)] = "打开了盘上的文件：" + os.readlink(f"/proc/{pid}/fd/{fd}")
                        break
                except OSError:
                    pass
            if int(pid) in out:
                continue
            with open(f"/proc/{pid}/maps") as f:
                for line in f:
                    parts = line.split(None, 5)
                    if len(parts) > 3 and parts[3] == maps_dev:
                        out[int(pid)] = "映射了盘上的文件：" + (parts[5].strip() if len(parts) > 5 else "")
                        break
        except OSError:
            continue
    return out


def describe_holders(t, files, namespaces):
    say("这块盘还被占着：", t.label)
    for pid, what in sorted(files.items()):
        say(f"  进程 {pid:<8} {comm(pid):<16} {what}", t.label)
    for ns, pids in namespaces.items():
        names = list(dict.fromkeys(comm(p) for p in pids))
        more = f" 等 {len(names)} 种" if len(names) > 6 else ""
        say(f"  挂载命名空间 {ns}（{len(pids)} 个进程：{'、'.join(names[:6])}{more}）里有这块盘的独立挂载", t.label)


def ask_holders(t, files, namespaces):
    """'retry', 'kill' or 'skip'."""
    describe_holders(t, files, namespaces)
    while True:
        ans = input("关掉它们后按回车重试；k = 结束上面这些进程（SIGTERM）；s = 跳过这块盘：").strip().lower()
        if ans in ("", "k", "s"):
            break
    if ans == "k":
        for pid in list(files) + [p for ps in namespaces.values() for p in ps]:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        time.sleep(3)
    return {"": "retry", "k": "kill", "s": "skip"}[ans]


def release(t):
    """Unmount t everywhere, asking the user to close what holds it. False to skip.

    Holders are looked for *before* unmounting, so a busy volume is left
    mounted (read-only) while the user deals with them.
    """
    while True:
        namespaces = ns_holders(t.dev)
        files = file_holders(t.dev)
        if not namespaces and not files:
            break
        if ask_holders(t, files, namespaces) == "skip":
            return False
    mounted, _, target = mount_state(t.dev)
    if mounted:
        r = run(["umount", target], check=False)
        if r.returncode != 0:
            say(f"umount 失败：{r.stderr.strip()}", t.label)
            return release(t) if ask_holders(t, file_holders(t.dev), ns_holders(t.dev)) != "skip" else False
    t.unmounted = True
    for _ in range(10):
        if not device_claimed(t.dev):
            return True
        time.sleep(0.5)
    while device_claimed(t.dev):
        namespaces = {ns: p for ns, p in ns_holders(t.dev).items()}
        if not namespaces:
            say("卸载后设备仍被占用，但找不到占用者（可能是内核里残留的 superblock，重启后再修）", t.label)
            restore_mount(t)
            return False
        if ask_holders(t, {}, namespaces) == "skip":
            restore_mount(t)
            return False
    return True


def restore_mount(t):
    """Put a volume we unmounted back (the kernel mounts a dirty volume read-only)."""
    if getattr(t, "unmounted", False) and t.mountpoint and not mount_state(t.dev)[0]:
        remount(t)
        r = run(["mount", t.mountpoint], check=False)
        say("已重新挂载（只读）" if r.returncode == 0 else f"重新挂载失败：{r.stderr.strip()}", t.label)
    t.unmounted = False


# --------------------------------------------------------------------------
# Rehearsal
# --------------------------------------------------------------------------

class Snapshot:
    """A writable copy-on-write view of a device; the device itself is never written."""

    def __init__(self, t, workdir):
        self.t = t
        self.cleanup = []
        cow = os.path.join(workdir, f"{t.name}.cow")
        if t.image:
            self.path = cow
            subprocess.run(["cp", "--reflink=auto", "--sparse=always", t.dev, cow], check=True)
            self.cleanup.append(lambda: os.unlink(cow))
            return
        try:
            origin = run(["losetup", "-r", "-f", "--show", t.dev]).stdout.strip()
            self.cleanup.append(lambda: run(["losetup", "-d", origin], check=False))
            with open(cow, "wb") as f:
                f.truncate(64 << 30)
            self.cleanup.append(lambda: os.unlink(cow))
            cowloop = run(["losetup", "-f", "--show", cow]).stdout.strip()
            self.cleanup.append(lambda: run(["losetup", "-d", cowloop], check=False))
            sectors = run(["blockdev", "--getsz", origin]).stdout.strip()
            self.dm = f"ntfs-fix-all-{t.name}-{os.getpid()}"
            run(["dmsetup", "create", self.dm, "--table", f"0 {sectors} snapshot {origin} {cowloop} N 8"])
            self.cleanup.append(lambda: run(["dmsetup", "remove", "--retry", self.dm], check=False))
            self.path = f"/dev/mapper/{self.dm}"
            self.origin = origin
        except Exception:
            self.close()
            raise

    def check(self):
        if self.t.image:
            return
        st = run(["dmsetup", "status", self.dm]).stdout
        if "Invalid" in st or "Overflow" in st:
            raise RuntimeError(f"快照写满或失效：{st.strip()}")

    def close(self):
        while self.cleanup:
            try:
                self.cleanup.pop()()
            except Exception as e:  # keep cleaning up
                say(f"清理失败：{e}", self.t.label)


def rehearse(t, workdir):
    def progress(msg):
        say(f"演练：{msg}", t.label)

    with open(t.logpath, "a") as log:
        snap = Snapshot(t, workdir)
        try:
            origin = t.dev if t.image else snap.origin
            progress("读取修复前的 MFT")
            vol = Volume(origin)
            before = vol.scan()
            t.orphans_before = orphan_extensions(before)
            t.dirty = is_dirty(origin, log, "before")
            res = repair(snap.path, log, "rehearsal", progress)
            snap.check()
            t.rehearsal = res
            progress("对比修复前后的 MFT")
            after_vol = Volume(snap.path)
            after = after_vol.scan()
            paths = PathResolver(vol, before, t.mountpoint or "")
            apaths = PathResolver(after_vol, after, t.mountpoint or "")
            lost = lost_records(before, after)
            t.before, t.lost_mft = before, set(lost)
            mentioned = {int(x) for r in res.passes for p in r.problems for x in INODE_RE.findall(p)}
            removed = [(int(m.group(1)), m.group(2), int(m.group(3)))
                       for m in (REMOVED_RE.search(p) for r in res.passes for p in r.problems) if m]
            for n, name, parent in removed:
                # The dropped index entry names the file even when its MFT record is unreadable.
                if n < before.count and paths.path(n).startswith("<MFT"):
                    paths.cache[n] = name if parent == ROOT_MFT else f"{paths.path(parent)}/{name}"
            unnamed = [n for n in set(lost) | mentioned
                       if FIRST_USER_MFT <= n < before.count and paths.path(n).startswith("<MFT")]
            if unnamed and t.mounted and t.mountpoint:
                # Damaged records have no readable $FILE_NAME; the directory index may still name them.
                progress(f"在只读挂载里按 inode 号找 {len(unnamed)} 个损坏记录的文件名")
                for n, path in names_by_walk(t.mountpoint, unnamed, time.monotonic() + 600).items():
                    paths.cache[n] = os.path.relpath(path, t.mountpoint)
            lost_paths = {n: paths.full(n) for n in lost}
            # Directory entries ntfsck drops whose record does not survive (e.g. it was already free).
            for n, name, parent in removed:
                survives = (before.in_use(n) and before.base[n] == 0 and after.in_use(n)
                            and after.base[n] == 0 and after.seq[n] == before.seq[n])
                if n not in lost_paths and not survives:
                    lost_paths[n] = paths.full(n) if n < before.count else f"{paths.full(parent)}/{name}"
            t.lost = sorted(lost_paths.items(), key=lambda x: x[1])
            t.moved = sorted(((n, paths.full(n), apaths.full(n)) for n in moved_records(before, after)),
                             key=lambda x: x[1])
            for p in (p for r in res.passes for p in r.problems):
                nums = [int(x) for x in INODE_RE.findall(p)]
                t.problems.append((p, [paths.full(n) for n in nums if FIRST_USER_MFT <= n < before.count]))
            after_vol.close()
            vol.close()
            log.write("\n===== problems\n" + "".join(f"{p}\t{' | '.join(ps)}\n" for p, ps in t.problems))
            log.write("\n===== lost records\n" + "".join(f"{n}\t{p}\n" for n, p in t.lost))
            log.write("\n===== moved records\n" + "".join(f"{n}\t{a}\t-> {b}\n" for n, a, b in t.moved))
        finally:
            snap.close()


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

def remount(t):
    """The snapshot and loop devices carry the same UUID; make sure /dev/disk/by-uuid points back."""
    run(["udevadm", "settle"], check=False)
    src = run(["findmnt", "--fstab", "--evaluate", "-rn", "-o", "SOURCE", t.mountpoint], check=False).stdout.strip()
    if src and os.path.realpath(unescape(src)) != t.dev:
        run(["udevadm", "trigger", "--action=change", t.dev], check=False)
        run(["udevadm", "settle"], check=False)


def show_plan(t, limit):
    say(f"\n== {t.label}（{t.dev}）==")
    if t.error:
        say(f"  ✗ 演练出错：{t.error}")
        return
    r = t.rehearsal
    first = r.passes[0]
    say(f"  卷状态：{'dirty' if t.dirty else '干净'}；"
        f"ntfsck 第一遍发现 {first.errors} 个错误，修复 {first.fixed} 个")
    if not r.ok:
        say(f"  ✗ 演练没能修好：{r.message}（不会动这块盘，见日志）")
        return
    if t.problems:
        groups = {}
        for line, ps in t.problems:
            g = groups.setdefault(re.sub(r"\d+", "N", line), [0, line, []])
            g[0] += 1
            g[2] += [p for p in ps if p not in g[2]]
        say(f"  ntfsck 报告的问题（{len(t.problems)} 条，按类型合并）：")
        for key, (count, example, ps) in groups.items():
            say(f"    - {example if count == 1 else key + f'  ×{count}'}")
            for p in ps[:5]:
                say(f"        → {p}")
            if len(ps) > 5:
                say(f"        → … 共 {len(ps)} 个，见日志")
    orphans = sorted(set(r.orphans))
    if orphans:
        say(f"  孤立的扩展 MFT 记录 {len(orphans)} 个（ntfsck 查不出，工具自己释放，不影响任何文件）：{ranges(orphans)}")
    if t.lost:
        say(f"  ⚠ 修复会丢弃以下 {len(t.lost)} 个文件/目录：")
        for n, p in t.lost[:limit]:
            say(f"    #{n:<9} {p}")
        if len(t.lost) > limit:
            say(f"    … 其余 {len(t.lost) - limit} 个见日志")
    else:
        say("  不会丢弃任何文件或目录")
    if t.moved:
        say(f"  以下 {len(t.moved)} 个文件/目录会被挪到别处（多半是 lost+found）：")
        for n, a, b in t.moved[:limit]:
            say(f"    #{n:<9} {a}  ⇒  {b}")
        if len(t.moved) > limit:
            say(f"    … 其余 {len(t.moved) - limit} 个见日志")
    if len(r.passes) > 1:
        say(f"  （演练中 ntfsck -y 跑了 {len(r.passes)} 遍才复查干净）")


def ranges(nums):
    out, start, prev = [], None, None
    for n in nums:
        if start is None:
            start = prev = n
        elif n == prev + 1:
            prev = n
        else:
            out.append(f"{start}" if start == prev else f"{start}-{prev}")
            start = prev = n
    if start is not None:
        out.append(f"{start}" if start == prev else f"{start}-{prev}")
    return ", ".join(out)


def needs_repair(t):
    return bool(t.dirty or t.lost or t.moved or t.problems or t.rehearsal.orphans
                or any(p.errors for p in t.rehearsal.passes))


def needs_work(t):
    return needs_repair(t) or (t.mounted and not t.mounted_rw)


def main():
    ap = argparse.ArgumentParser(
        prog="ntfs-fix-all",
        description="检查并修复只读/脏的 NTFS 数据盘：先在 dm 快照上演练，列出会丢弃的条目，确认后再修真盘。")
    ap.add_argument("targets", nargs="*", help="挂载点或设备（默认：fstab 里所有 NTFS 卷）")
    ap.add_argument("-n", "--dry-run", action="store_true", help="只演练和报告，不修真盘")
    ap.add_argument("--limit", type=int, default=200, help="每类最多列出多少条（默认 200，完整列表在日志里）")
    ap.add_argument("--image", action="store_true", help=argparse.SUPPRESS)  # test mode: targets are image files
    args = ap.parse_args()

    if os.geteuid() != 0 and not args.image:
        exe = os.path.abspath(sys.argv[0])
        m = re.fullmatch(r"\.(.+)-wrapped", os.path.basename(exe))
        if m:  # python sees makeWrapper's inner script; re-run the wrapper so PATH and tool paths are set
            exe = os.path.join(os.path.dirname(exe), m.group(1))
        os.execvp("sudo", ["sudo", "--", exe, *sys.argv[1:]])

    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    base_log = os.environ.get("NTFS_FIX_ALL_LOGDIR", "/var/log/ntfs-fix-all")
    logdir = os.path.join(base_log, stamp)
    workdir = os.environ.get("NTFS_FIX_ALL_WORKDIR", "/var/tmp/ntfs-fix-all")
    os.makedirs(logdir, exist_ok=True)
    os.makedirs(workdir, exist_ok=True)

    targets = resolve_targets(args)
    if not args.image:
        os.chdir("/")  # our own cwd must not keep a volume busy
    if not targets:
        raise SystemExit("fstab 里没有 NTFS 卷")
    todo = []
    for t in targets:
        t.logpath = os.path.join(logdir, f"{t.name}.log")
        if not t.image:
            t.mounted, t.mounted_rw, target = mount_state(t.dev)
            if t.mounted and t.mountpoint is None:
                t.mountpoint = target
        if t.mounted_rw:
            say(f"{t.label}：已读写挂载，跳过（读写挂载时没法检查）")
            continue
        todo.append(t)
    if not todo:
        return 0

    say(f"演练 {len(todo)} 块盘（真盘保持只读，不会被写入），日志：{logdir}")
    ex = concurrent.futures.ThreadPoolExecutor(len(todo))
    futs = {ex.submit(rehearse, t, workdir): t for t in todo}
    try:
        for f in concurrent.futures.as_completed(futs):
            t = futs[f]
            try:
                f.result()
            except Exception as e:
                t.error = str(e)
                with open(t.logpath, "a") as log:
                    log.write("\n===== rehearsal error\n" + traceback.format_exc())
    except KeyboardInterrupt:
        say("\n中断：停止演练、清理快照（真盘没有改动）")
        aborting.set()
        kill_children()
        ex.shutdown(wait=True)
        return 130
    ex.shutdown(wait=True)

    for t in todo:
        show_plan(t, args.limit)
    fixable = [t for t in todo if not t.error and t.rehearsal.ok and needs_work(t)]
    for t in todo:
        if not t.error and t.rehearsal.ok and not needs_work(t):
            say(f"\n{t.label}：干净，无需处理")
    if not fixable:
        return 0 if all(not t.error and t.rehearsal.ok for t in todo) else 1
    if args.dry_run:
        say("\n--dry-run：没有修改真盘")
        return 0

    say("")
    names = "、".join(t.label for t in fixable)
    if input(f"确认丢弃以上条目并修复 {names}？输入 yes 继续：").strip() != "yes":
        say("已取消，真盘没有改动")
        return 1

    ready = []
    try:
        for t in fixable:
            if t.image or release(t):
                ready.append(t)
            else:
                say("跳过", t.label)
    except (KeyboardInterrupt, EOFError):
        say("\n中断：把已卸载的盘挂回去，真盘没有改动")
        for t in fixable:
            restore_mount(t)
        return 130

    def fix(t):
        if not needs_repair(t):
            res = RepairResult()  # clean but mounted read-only: just mount it again
            res.ok = True
            return res
        with open(t.logpath, "a") as log:
            res = repair(t.dev, log, "real", lambda m: say(f"修复：{m}", t.label))
        if res.ok:
            vol = Volume(t.dev)
            try:
                real = set(lost_records(t.before, vol.scan()))
            finally:
                vol.close()
            if real != t.lost_mft:
                res.message = (f"真盘丢弃的 MFT 记录与演练不同：多了 {ranges(sorted(real - t.lost_mft)) or '无'}，"
                               f"少了 {ranges(sorted(t.lost_mft - real)) or '无'}")
        return res

    signal.signal(signal.SIGINT, lambda *_: say("修复进行中，不能中断（等它跑完）"))

    results = {}
    with concurrent.futures.ThreadPoolExecutor(max(1, len(ready))) as ex:
        futs = {ex.submit(fix, t): t for t in ready}
        for f in concurrent.futures.as_completed(futs):
            t = futs[f]
            try:
                results[t] = f.result()
            except Exception as e:
                results[t] = None
                say(f"修复出错：{e}", t.label)

    rc = 0
    for t in ready:
        res = results.get(t)
        if not res or not res.ok:
            rc = 1
            say(f"✗ 没修好：{res.message if res else '异常'}；保持卸载状态，见 {t.logpath}", t.label)
            continue
        if res.message:
            say(f"注意：{res.message}（详见 {t.logpath}）", t.label)
        if sorted(set(res.orphans)) != sorted(set(t.rehearsal.orphans)) and needs_repair(t):
            say(f"注意：真盘释放的孤立扩展记录（{ranges(sorted(set(res.orphans))) or '无'}）与演练不同", t.label)
        if t.mountpoint and not t.image:
            remount(t)
            r = run(["mount", t.mountpoint], check=False)
            mounted, rw, _ = mount_state(t.dev)
            if mounted and rw:
                say(f"✓ 已修复并读写挂载到 {t.mountpoint}", t.label)
            else:
                rc = 1
                say(f"✗ 修复完成但挂载结果不对（{r.stderr.strip() or ('只读' if mounted else '未挂载')}）", t.label)
        else:
            say("✓ 已修复", t.label)
    say(f"日志：{logdir}")
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        say("\n中断")
        sys.exit(130)
