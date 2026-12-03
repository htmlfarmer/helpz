# shellcheck shell=bash
# ============================================================================
# macos.sh - macOS installer media support for bootablez
# ----------------------------------------------------------------------------
# Apple's macOS installers are not ISO files and not plain disk images:
#
#   * a .dmg is a UDIF container wrapping a disk image. Writing the .dmg to a
#     stick with dd gives a stick that will NOT boot - the payload inside is
#     compressed. It has to be unwrapped first (lib/macimg.py dmg2raw).
#   * the unwrapped image holds a GPT with an Apple HFS+ volume, and the volume
#     carries /System/Library/CoreServices/boot.efi - the startup file the Mac
#     firmware loads. That is what makes the stick bootable.
#   * the full offline installer also needs the OS payload (InstallESD.dmg)
#     INSIDE the HFS+ volume, at
#     "Install macOS X.app/Contents/SharedSupport/". No dd can put a file
#     inside a filesystem, so that step needs a mounted HFS+ volume.
#
# So there are three things this file knows how to do:
#
#   macos_catalog        fetch Apple's software-update catalog
#   macos_products       list the macOS installer media it offers (version, size)
#   macos_download VER   download the media for a macOS version
#   macos_build VER OUT  assemble a bootable macOS disk image (offline)
#   macos_boot_help      the boot keys, for Mac and PC keyboards alike
#
# The catalog is the source of truth: Apple's own index lists every macOS
# installer still on the CDN with its exact build, so no URL is ever hard
# coded here and a version that Apple drops simply stops being offered.
# ============================================================================

MACOS_CATALOG_URLS=(
    "https://swscan.apple.com/content/catalogs/others/index-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog.gz"
    "https://swscan.apple.com/content/catalogs/others/index-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog.gz"
    "https://swscan.apple.com/content/catalogs/others/index-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog.gz"
)

# macimg_script → path to the helper that unwraps Apple's .dmg files
#
# The helper is Python, but this suite publishes lib/*.sh only, so it travels
# inside this file and is written out on first use.
macimg_script() {
    local dir out
    dir=$(macos_dir 2>/dev/null || printf '%s' "${TMPDIR:-/tmp}")
    mkdir -p "$dir" 2>/dev/null || dir="${TMPDIR:-/tmp}"
    out="$dir/macimg.py"
    if ! grep -q 'macimg version: 5' "$out" 2>/dev/null; then
        cat > "$out" <<'MACIMG_PY_EOF'
# macimg version: 5
"""macimg — helper for Apple's macOS installer media, used by bootablez.

Four jobs, all pure stdlib (no dmg2img, no 7-Zip needed):

  probe <file>            what is this file?  iso9660 | udif | macos | raw
  dmg2raw <in.dmg> <out>   Apple UDIF (.dmg) -> raw disk image
  partoff <file>           "<offset> <size>" of the Apple HFS+ partition
                          (bytes; "0 0" = the file is not a partitioned image)
  pkgextract <pkg> <name> <out>
                          pull one file out of an Apple flat package (.pkg)

The .dmg support matters because Apple's own installers are UDIF containers
wrapping a disk image, and a UDIF is NOT a disk image: writing it to a stick
with dd produces a stick that will not boot. It has to be unwrapped first.

Two UDIF block layouts exist and both are handled:

  * "container" (current) — one `mish` container per partition, each with its
    own header; descriptor sector_start values are RELATIVE to the container's
    first_sector.
  * "classic" (older)     — one `mish` blob holding every chunk of one blkx
    entry; descriptor sector_start values are ABSOLUTE.

They are told apart by validating the descriptors against the header rather
than by trusting a magic number.
"""
import base64
import gzip
import io
import os
import plistlib
import re
import struct
import sys
import tarfile
import xml.etree.ElementTree as ET
import zlib

# UDIF block types
ZERO, RAW, IGNORE = 0x00000000, 0x00000001, 0x00000002
ZLIB, BZIP2, LZFSE, LZMA, COMMENT = 0x80000005, 0x80000006, 0x80000007, 0x80000008, 0xFFFFFFFF
MISH_HEADER = 84      # bytes of mish header before the descriptor table
DESC_LEN = 40         # bytes per descriptor


# --------------------------------------------------------------------------- #
# UDIF reading
# --------------------------------------------------------------------------- #
def read_udif(path):
    """→ (data_fork_offset, blocks) where blocks is a list of dicts."""
    size = os.path.getsize(path)
    with open(path, 'rb') as f:
        f.seek(-512, 2)
        koly = f.read(512)
        if koly[:4] != b'koly':
            raise ValueError('not a UDIF image (no koly trailer)')
        data_off, data_len = struct.unpack('>QQ', koly[24:40])
        xml_off, xml_len = struct.unpack('>QQ', koly[216:232])
        f.seek(xml_off)
        plist = plistlib.loads(f.read(xml_len))

    blocks = []
    rsrc = plist.get('resource-fork', {})
    for entry in rsrc.get('blkx', []):
        for name, blob in entry.items():
            if not isinstance(blob, bytes):
                continue
            blocks.extend(parse_blkx(blob, name))
    blocks.sort(key=lambda b: b['sector'])
    return data_off, blocks


def parse_blkx(blob, name):
    """A blkx entry is either a mish container (bytes) or classic XML."""
    out = []
    if blob[:4] == b'mish':
        out.extend(parse_mish_container(blob, name))
    else:
        # classic: XML plist holding <blkx><data>…base64 mish…</data></blkx>
        try:
            inner = plistlib.loads(blob)
        except Exception:
            return out
        for chunk in inner.get('blkx', []):
            data = chunk.get('Data')
            if not data:
                continue
            if isinstance(data, str):
                data = base64.b64decode(data)
            if data[:4] == b'mish':
                out.extend(parse_mish_classic(data, chunk.get('Name', name)))
    return out


def mish_header(blob):
    """→ (first_sector, sector_count, desc_start)."""
    first_sector, sector_count = struct.unpack('>QQ', blob[8:24])
    return first_sector, sector_count


def parse_mish_container(blob, name):
    """One container = one partition; descriptors are relative to first_sector."""
    first_sector, sector_count = mish_header(blob)
    out = []
    for i in range((len(blob) - MISH_HEADER) // DESC_LEN):
        p = MISH_HEADER + DESC_LEN * i
        t, _cmt = struct.unpack('>II', blob[p:p + 8])
        ss, sc, co, cl = struct.unpack('>QQQQ', blob[p + 8:p + 40])
        out.append(dict(type=t, sector=first_sector + ss, sectors=sc,
                        coff=co, clen=cl, name=name))
    return out


def parse_mish_classic(blob, name):
    """Classic layout: one blob, many chunks, absolute sector numbers."""
    first_sector, sector_count = mish_header(blob)
    out = []
    for i in range((len(blob) - MISH_HEADER) // DESC_LEN):
        p = MISH_HEADER + DESC_LEN * i
        t, _cmt = struct.unpack('>II', blob[p:p + 8])
        ss, sc, co, cl = struct.unpack('>QQQQ', blob[p + 8:p + 40])
        # classic descriptors are absolute; if they look relative, add the base
        if ss < first_sector:
            ss += first_sector
        out.append(dict(type=t, sector=ss, sectors=sc, coff=co, clen=cl, name=name))
    return out


def udif_to_raw(dmg, out):
    data_off, blocks = read_udif(dmg)
    total = sum(b['sectors'] for b in blocks if b['type'] != COMMENT)
    total_bytes = total * 512
    print(f'{os.path.basename(dmg)}: {len(blocks)} blocks, {total} sectors, '
          f'{total_bytes:,} bytes ({total_bytes / 1e9:.2f} GB)')
    with open(dmg, 'rb') as f, open(out, 'wb') as o:
        o.truncate(total_bytes)
        for b in blocks:
            t = b['type']
            if t == COMMENT:
                continue
            start = b['sector'] * 512
            length = b['sectors'] * 512
            if t == ZERO:
                continue
            if t == IGNORE:
                continue
            if t == RAW:
                f.seek(data_off + b['coff'])
                o.seek(start)
                left = b['clen']
                while left > 0:
                    chunk = f.read(min(1 << 20, left))
                    if not chunk:
                        raise ValueError('unexpected EOF in the data fork')
                    o.write(chunk)
                    left -= len(chunk)
            elif t == ZLIB:
                f.seek(data_off + b['coff'])
                raw = zlib.decompress(f.read(b['clen']))
                if len(raw) != length:
                    raise ValueError(f'block mismatch at sector {b["sector"]}: '
                                     f'{len(raw)} != {length}')
                o.seek(start)
                o.write(raw)
            else:
                raise ValueError(f'unsupported block type 0x{t:08x}')
    print(f'wrote {out}: {total_bytes:,} bytes')


# --------------------------------------------------------------------------- #
# Flat package (.pkg / XAR)
# --------------------------------------------------------------------------- #
def xar_toc(path):
    """→ (toc_xml, heap_base)."""
    with open(path, 'rb') as f:
        head = f.read(64)
        if head[:4] != b'xar!':
            raise ValueError('not a XAR archive')
        start = head.find(b'\x78\xda')
        if start < 0:
            start = head.find(b'\x78\x9c')
        if start < 0:
            raise ValueError('no zlib TOC in the header')
        f.seek(start)
        d = zlib.decompressobj()
        out = bytearray()
        consumed = 0
        while not d.eof:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            out += d.decompress(chunk)
            consumed += len(chunk)
        consumed -= len(d.unused_data)
        return bytes(out), start + consumed


def xar_entries(toc_xml):
    root = ET.fromstring(toc_xml)
    toc = root.find('toc')
    if toc is None:
        toc = root
    out = {}

    def walk(node, prefix):
        for child in node.findall('file'):
            name = child.findtext('name')
            data = child.find('data')
            if data is None:
                continue
            out[prefix + name] = dict(
                enc=data.findtext('encoding'),
                size=int(data.findtext('size') or 0),
                offset=int(data.findtext('offset') or 0),
                length=int(data.findtext('length') or 0))
            walk(child, prefix + name + '/')
    walk(toc, '')
    return out


def pkg_extract(pkg, wanted, out):
    toc_xml, heap_base = xar_toc(pkg)
    entries = xar_entries(toc_xml)
    if wanted not in entries:
        raise ValueError(f'{wanted} not in the package; it holds: {list(entries)[:10]}')
    e = entries[wanted]
    with open(pkg, 'rb') as f:
        f.seek(heap_base + e['offset'])
        blob = f.read(e['length'])
    if e['enc'] in ('application/x-gzip', 'application/gzip'):
        blob = gzip.decompress(blob)
    if len(blob) > 262 and blob[257:262] == b'ustar':
        with tarfile.open(fileobj=io.BytesIO(blob)) as tf:
            for nm in tf.getnames():
                if os.path.basename(nm) == wanted:
                    data = tf.extractfile(nm).read()
                    with open(out, 'wb') as o:
                        o.write(data)
                    print(f'wrote {out}: {len(data):,} bytes')
                    return
        raise ValueError(f'{wanted} not inside the payload tar')
    with open(out, 'wb') as o:
        o.write(blob)
    print(f'wrote {out}: {len(blob):,} bytes')


# --------------------------------------------------------------------------- #
# probe
# --------------------------------------------------------------------------- #
def is_iso(path):
    try:
        with open(path, 'rb') as f:
            f.seek(32769)
            return f.read(5) == b'CD001'
    except OSError:
        return False


def is_udif(path):
    try:
        size = os.path.getsize(path)
        if size < 512:
            return False
        with open(path, 'rb') as f:
            f.seek(-512, 2)
            return f.read(4) == b'koly'
    except OSError:
        return False


def gpt_map(path):
    """→ list of (start_lba, end_lba, type_guid, name) for a GPT image."""
    out = []
    try:
        with open(path, 'rb') as f:
            f.seek(512)
            hdr = f.read(512)
        if hdr[:8] != b'EFI PART':
            return out
        entry_lba, = struct.unpack('<Q', hdr[72:80])
        num, esz = struct.unpack('<II', hdr[80:88])
        with open(path, 'rb') as f:
            f.seek(entry_lba * 512)
            table = f.read(num * esz)
        for i in range(num):
            e = table[i * esz:(i + 1) * esz]
            if e[:16] == b'\x00' * 16:
                continue
            first, last = struct.unpack('<QQ', e[32:48])
            name = e[56:128].decode('utf-16-le', errors='replace').rstrip('\x00')
            out.append((first, last, guid_str(e[:16]), name))
    except OSError:
        pass
    return out


def guid_str(raw):
    """GPT stores type GUIDs mixed-endian; render them the canonical way."""
    if len(raw) != 16:
        return ''
    a, = struct.unpack('<I', raw[0:4])
    b, = struct.unpack('<H', raw[4:6])
    c, = struct.unpack('<H', raw[6:8])
    d = raw[8:16].hex().upper()
    return f'{a:08X}-{b:04X}-{c:04X}-{d[0:4]}-{d[4:16]}'


APPLE_HFS_GUID = '48465300-0000-11AA-AA11-00306543ECAC'
APPLE_HFS_PLUS = APPLE_HFS_GUID
APPLE_EFI_GUID = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'


def find_name(path, name, limit=None):
    """First offset of an HFS+ CATALOG NAME, or -1.

    Catalog keys are UTF-16BE, so searching the ASCII bytes finds the name
    only when it happens to appear inside some file's CONTENTS — which is
    how a package wrapper got reported as a full installer. Search the
    encoding the catalog actually uses.
    """
    return find_bytes(path, name.encode('utf-16-be'), limit)


def probe(path):
    size = os.path.getsize(path)
    kind = 'raw'
    detail = ''
    if is_iso(path):
        kind = 'iso9660'
    elif is_udif(path):
        kind = 'udif'
        try:
            _off, blocks = read_udif(path)
            total = sum(b['sectors'] for b in blocks if b['type'] != COMMENT)
            detail = f'udif {total * 512:,} bytes uncompressed'
        except Exception as exc:
            detail = f'udif (unreadable: {exc})'
    else:
        parts = gpt_map(path)
        apple = [p for p in parts if p[2] == APPLE_HFS_GUID]
        if apple:
            kind = 'macos'
            first, last, _g, name = apple[0]
            detail = (f'macOS volume at LBA {first}..{last} '
                       f'({(last - first + 1) * 512 / 1e9:.2f} GB)')
            # What is IN the volume, read from the HFS+ catalog (UTF-16BE).
            # Searching the ASCII bytes instead reported a package wrapper as
            # a full installer: InstallOS.dmg holds a folder called
            # "Install macOS" and a Bom listing "Install macOS Sierra.app" in
            # plain ASCII, so the byte search printed "has installer app" for
            # a .pkg that can never boot. Say what is really there, including
            # the absence of the payload, which is what makes an installer
            # come up as "damaged" on the Mac.
            has_app = find_name(path, '.app') >= 0
            has_payload = find_name(path, 'InstallESD.dmg') >= 0
            has_pkg = find_name(path, 'InstallOS.pkg') >= 0
            if has_app and has_payload:
                detail += ', installer app WITH its payload (InstallESD.dmg)'
            elif has_app:
                detail += ', installer app but NO payload (SharedSupport empty)'
            elif has_pkg:
                detail += ', package wrapper only — NOT a bootable installer'
            else:
                detail += ', no installer app found'
            if find_name(path, 'boot.efi') >= 0:
                detail += ', has boot.efi'
            # will it BOOT a Mac? two ways: an EFI system partition carrying
            # a loader, or the HFS+ volume carrying the startup file
            # (/System/Library/CoreServices/boot.efi). Apple's own installer
            # disk images have an EMPTY EFI partition — writing one of those
            # to a stick gives a stick that does not boot.
            bootable = 0
            for p0, p1, guid, _pn in parts:
                if guid == APPLE_EFI_GUID:
                    if find_bytes(path, b'.efi', limit=(p1 + 1) * 512) >= 0:
                        bootable = 1
            # on the HFS+ side the name lives in the catalog, UTF-16BE
            if not bootable and find_name(path, 'boot.efi') >= 0:
                bootable = 1
            print(f'boot={bootable}')
    print(f'kind={kind}')
    print(f'size={size}')
    print(f'detail={detail}')
    for first, last, guid, name in gpt_map(path):
        print(f'part={first},{last},{guid},{name}')


def find_bytes(path, needle, limit=None):
    """First offset of `needle` in the file, or -1."""
    try:
        with open(path, 'rb') as f:
            while True:
                chunk = f.read(1 << 22)
                if not chunk:
                    return -1
                i = chunk.find(needle)
                if i >= 0:
                    return f.tell() - len(chunk) + i
                if limit and f.tell() > limit:
                    return -1
    except OSError:
        return -1


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    cmd = sys.argv[1]
    if cmd == 'dmg2raw' and len(sys.argv) == 4:
        udif_to_raw(sys.argv[2], sys.argv[3])
    elif cmd == 'pkgextract' and len(sys.argv) == 5:
        pkg_extract(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == 'probe' and len(sys.argv) == 3:
        probe(sys.argv[2])
    elif cmd == 'partoff' and len(sys.argv) == 3:
        # prints "<offset> <size>" in bytes for the Apple HFS+ partition, or
        # "0 0" when the file is not a partitioned image.
        #
        # BOTH numbers matter. Apple's BaseSystem images are GPT disk images
        # whose file runs ~134 MB PAST the partition, and the kernel looks for
        # the backup volume header at the end of the DEVICE it was handed:
        # a loop device that overhangs the partition makes it read zeros there
        # and reject a perfectly good volume with
        # "invalid secondary volume header". Size the device to the partition
        # (offset + sizelimit) and the header is where it expects it.
        for first, last, guid, _name in gpt_map(sys.argv[2]):
            if guid == APPLE_HFS_GUID:
                print(first * 512, (last - first + 1) * 512)
                break
        else:
            print(0, 0)
    else:
        print(__doc__)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
MACIMG_PY_EOF
    fi
    printf '%s' "$out"
}

# macos_dir → where media is cached
macos_dir() {
    printf '%s' "${BOOTABLEZ_MACOS_DIR:-$HOME/.cache/bootablez/macos}"
}

macos_have_python() {
    command -v python3 >/dev/null 2>&1
}

macos_have_curl() {
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1
}

# fetch a URL into a file: macos_fetch <url> <file>
macos_fetch() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 -C - -o "$out" "$url" 2>/dev/null
    else
        wget -q -c -O "$out" "$url" 2>/dev/null
    fi
}

# macos_fetch_catalog → cache the catalog(s), echo the paths
# Every era of macOS lives in its own merged catalog, and the newer ones do
# not list the older versions — so all of them are fetched and the product
# lists are merged.
macos_fetch_catalog() {
    local dir url cache n=0
    dir=$(macos_dir)
    mkdir -p "$dir" 2>/dev/null || return 1
    for url in "${MACOS_CATALOG_URLS[@]}"; do
        n=$((n+1))
        cache="$dir/catalog-$n.sucatalog.gz"
        if [[ ! -s "$cache" ]]; then
            macos_fetch "$url" "$cache" || { rm -f "$cache"; continue; }
        fi
        [[ -s "$cache" ]] && printf '%s\n' "$cache"
    done
    return 0
}

# macos_products <catalog>... → TSV: id, installinfo-url, basesystem-url, esd-url
# macos_products uses python3 to read Apple's plist catalog
macos_products() {
    macos_have_python || return 1
    python3 - "$@" <<'PY' 2>/dev/null
import gzip, plistlib, re, sys

seen = set()
for path in sys.argv[1:]:
    try:
        with gzip.open(path, 'rb') as f:
            cat = plistlib.loads(f.read())
    except Exception:
        continue
    for pid, prod in cat.get('Products', {}).items():
        if not isinstance(prod, dict):
            continue
        if pid in seen:
            continue
        pkgs = prod.get('Packages') or []
        urls = {}
        for p in pkgs:
            if not isinstance(p, dict):
                continue
            u = p.get('URL', '')
            if not u:
                continue
            name = u.rsplit('/', 1)[-1]
            if name in ('BaseSystem.dmg', 'InstallESDDmg.pkg', 'InstallESD.dmg',
                        'InstallInfo.plist', 'BaseSystem.chunklist',
                        'AppleDiagnostics.dmg', 'AppleDiagnostics.chunklist'):
                urls[name] = u
        if 'BaseSystem.dmg' not in urls or 'InstallInfo.plist' not in urls:
            continue
        esd = urls.get('InstallESDDmg.pkg') or urls.get('InstallESD.dmg')
        if not esd:
            continue
        seen.add(pid)
        print('\t'.join([pid, urls['InstallInfo.plist'], urls['BaseSystem.dmg'], esd]))
PY
}

# macos_version <installinfo.plist> → the full version, e.g. 10.13.6.0.0.1544783150
macos_version() {
    macos_have_python || return 1
    python3 - "$1" <<'PY' 2>/dev/null
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    p = plistlib.loads(f.read())
print((p.get('System Image Info') or {}).get('version', ''))
PY
}

# macos_versions → TSV: version, size, build, full-version
# Apple's catalog lists every BUILD of every version; the same version shows
# up several times. The full version string sorts them: the newest build of a
# version is the one with the highest trailing number.
macos_versions() {
    local row id info_url base_url esd_url dir tmp ver esd_size
    local -a catalogs
    macos_have_python || return 1
    macos_have_curl || return 1
    mapfile -t catalogs < <(macos_fetch_catalog) || true
    [[ ${#catalogs[@]} -gt 0 ]] || return 1
    dir=$(macos_dir); mkdir -p "$dir"
    while IFS=$'\t' read -r id info_url base_url esd_url; do
        [[ -n "$info_url" ]] || continue
        tmp="$dir/.info-$id.plist"
        macos_fetch "$info_url" "$tmp" || continue
        ver=$(macos_version "$tmp")
        [[ -n "$ver" ]] || { rm -f "$tmp"; continue; }
        # the marketing version is the first two components: 10.13.6.0.0.x → 10.13
        local short="${ver%%.*}" rest="${ver#*.}"
        short="$short.${rest%%.*}"
        esd_size=$(curl -sI "$esd_url" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2; exit}')
        printf '%s\t%s\t%s\t%s\n' "$short" "${esd_size:-0}" "$id" "$ver"
        rm -f "$tmp"
    done < <(macos_products "${catalogs[@]}")
}

# macos_versions_best → the same list, one line per macOS version: the newest
# build of each. Apple's catalog lists every build, and the same version
# appears several times.
macos_versions_best() {
    macos_versions | awk -F'\t' '
        { if (!($1 in seen)) { seen[$1]=1; order[++n]=$1 }
          if (best[$1] == "" || best[$1] < $4) { best[$1]=$4; line[$1]=$0 } }
        END { for (i=1; i<=n; i++) print line[order[i]] }'
}

# macos_list → the macOS versions Apple's catalog offers, with sizes
macos_list() {
    local ver size build full
    printf '  %-9s %-9s %s\n' "VERSION" "SIZE" "BUILD"
    while IFS=$'\t' read -r ver size build full; do
        [[ -n "$ver" ]] || continue
        printf '  %-9s %-9s %s\n' "$ver" "$(humansize "$size")" "$build"
    done < <(macos_versions_best)
}

# macos_volname <version> → the volume name Apple's createinstallmedia leaves
# behind. Naming the built volume after the recovery image ("OS X Base System")
# gave a stick that booted as "OS X Base System" in the Startup Manager, while
# Apple's own media is called "Install macOS High Sierra" — which is also the
# name the verification step looks for under /Volumes.
macos_volname() {
    case "$1" in
        10.13) printf '%s' "Install macOS High Sierra" ;;
        10.12) printf '%s' "Install macOS Sierra" ;;
        10.11) printf '%s' "Install OS X El Capitan" ;;
        10.14) printf '%s' "Install macOS Mojave" ;;
        10.15) printf '%s' "Install macOS Catalina" ;;
        *)     printf '%s' "Install macOS" ;;
    esac
}

# macos_download <version> → fetch the media into the cache; echoes the dir
macos_download() {
    local want="$1" row id info_url base_url esd_url dir tmp ver
    local -a catalogs
    macos_have_python || { warn "macos: needs python3"; return 1; }
    macos_have_curl || { warn "macos: needs curl or wget"; return 1; }
    mapfile -t catalogs < <(macos_fetch_catalog) || true
    [[ ${#catalogs[@]} -gt 0 ]] || { warn "macos: cannot reach Apple's catalog"; return 1; }
    dir=$(macos_dir); mkdir -p "$dir"

    # find the product for the version we want: the NEWEST build of it
    local found_id="" found_info="" found_base="" found_esd="" found_full=""
    while IFS=$'\t' read -r id info_url base_url esd_url; do
        [[ -n "$info_url" ]] || continue
        tmp="$dir/.info-$id.plist"
        macos_fetch "$info_url" "$tmp" || continue
        ver=$(macos_version "$tmp")
        if [[ "$ver" == "$want" || "$ver" == "$want."* ]]; then
            if [[ -z "$found_full" || "$found_full" < "$ver" ]]; then
                found_id="$id"; found_info="$info_url"; found_base="$base_url"
                found_esd="$esd_url"; found_full="$ver"
            fi
        fi
        rm -f "$tmp"
    done < <(macos_products "${catalogs[@]}")
    [[ -n "$found_id" ]] || { warn "macos: Apple's catalog does not offer macOS $want" >&2; return 1; }
    info "macOS $found_full (build $found_id)" >&2

    local out="$dir/$want"
    mkdir -p "$out"
    # messages go to stderr: stdout of this function IS the returned path
    info "macOS $want → $out" >&2

    # Ask before the multi-gigabyte fetch — but only when something is
    # actually missing; a complete cache should not nag.
    local need=0 fname
    for fname in BaseSystem.dmg BaseSystem.chunklist InstallInfo.plist AppleDiagnostics.dmg InstallESD.dmg; do
        [[ -s "$out/$fname" ]] || need=1
    done
    if (( need )) && declare -F confirm_heavy >/dev/null 2>&1; then
        local esd_len
        esd_len=$(curl -sI --max-time 20 "$found_esd" 2>/dev/null | tr -d '\r' | awk 'tolower($1)=="content-length:"{print $2; exit}')
        confirm_heavy "download macOS $found_full from Apple's catalog (build $found_id)" \
            "payload $(humansize "${esd_len:-0}") → $out" || return 1
    fi

    # macos_products hands over the FULL BaseSystem.dmg URL, not the folder
    # it lives in. Appending the filename to it asked Apple for
    # ".../BaseSystem.dmg/BaseSystem.dmg" and got a 404, so every download
    # died on its very first file — --macos-build could never work. Take the
    # last path segment off: what is left is the directory all of these ship
    # in (the payload below already arrives as a full URL and is untouched).
    local base="${found_base%/*}"
    local name
    for name in BaseSystem.dmg BaseSystem.chunklist InstallInfo.plist AppleDiagnostics.dmg; do
        if [[ -s "$out/$name" ]]; then
            info "have $name" >&2
            continue
        fi
        info "downloading $name …" >&2
        macos_fetch "$base/$name" "$out/$name" || { warn "macos: failed to fetch $name"; return 1; }
    done

    # the payload ships as a flat package; the DMG inside it is the real image
    if [[ ! -s "$out/InstallESD.dmg" ]]; then
        if [[ ! -s "$out/InstallESDDmg.pkg" ]]; then
            info "downloading InstallESDDmg.pkg (this is the big one, several GB) …" >&2
            macos_fetch "$found_esd" "$out/InstallESDDmg.pkg" || { warn "macos: failed to fetch the payload"; return 1; }
        fi
        info "unpacking InstallESD.dmg from the package …" >&2
        python3 "$(macimg_script)" pkgextract "$out/InstallESDDmg.pkg" InstallESD.dmg "$out/InstallESD.dmg" \
            >&2 || { warn "macos: could not unpack the payload"; return 1; }
        # the .pkg is only the container the DMG came in — keeping it cost
        # several GB of disk for something that will never be read again
        rm -f "$out/InstallESDDmg.pkg"
    fi

    printf '%s' "$out"
}

# macos_build <version-dir> <out.img> → assemble a bootable macOS disk image
#
# The result is a GPT disk image with ONE Apple HFS+ partition holding the
# whole recovery/install system plus the payload inside the installer's
# SharedSupport — the same thing Apple's createinstallmedia puts on a stick,
# built without a Mac.
#
# It is built as a FILE, not straight onto the stick, so that the normal
# write path (rails, progress, verify) still applies to it.
#
# macos_build <media-dir> <out.img> [version]
macos_build() {
    local src="$1" out="$2"
    # third argument is the version (10.13 …); fall back to the media dir's
    # own name, which macos_download creates as .../macos/<version>
    local volname
    volname=$(macos_volname "${3:-$(basename -- "$src")}")
    macos_have_python || { warn "macos: needs python3"; return 1; }
    # mkfs.hfsplus comes from hfsprogs — it is small, and asking the user to
    # leave the flow to install it by hand is how this path used to die.
    # sudo_run prompts here when root is needed, like the rest of the suite.
    if ! command -v mkfs.hfsplus >/dev/null 2>&1; then
        info "macos: installing hfsprogs (mkfs.hfsplus)"
        if command -v apt-get >/dev/null 2>&1; then
            sudo_run apt-get update -qq >/dev/null 2>&1 || true
            sudo_run apt-get install -y hfsprogs >/dev/null 2>&1 || true
        elif command -v pacman >/dev/null 2>&1; then
            sudo_run pacman -S --noconfirm --needed hfsprogs >/dev/null 2>&1 || true
        elif command -v dnf >/dev/null 2>&1; then
            sudo_run dnf install -y hfsprogs >/dev/null 2>&1 || true
        fi
        # the package lands in /usr/sbin, which is not in every user's PATH —
        # without this the tool reports "missing" right after installing it
        if ! command -v mkfs.hfsplus >/dev/null 2>&1; then
            local _hp
            for _hp in /usr/sbin /sbin /usr/local/sbin; do
                [[ -x "$_hp/mkfs.hfsplus" ]] && { PATH="$PATH:$_hp"; break; }
            done
        fi
    fi
    command -v mkfs.hfsplus >/dev/null 2>&1 || {
        warn "macos: needs hfsprogs for mkfs.hfsplus (sudo apt install hfsprogs)"
        return 1
    }
    command -v sfdisk >/dev/null 2>&1 || { warn "macos: needs sfdisk (util-linux)"; return 1; }

    # Ask before the heavy part: this reads and writes several GB and takes
    # minutes. The erase box comes later, because it needs an image to exist.
    if declare -F confirm_heavy >/dev/null 2>&1; then
        local est=0 f2
        for f2 in "$src/InstallESD.dmg" "$src/BaseSystem.dmg" "$src/AppleDiagnostics.dmg"; do
            [[ -f "$f2" ]] && est=$(( est + $(stat -c %s -- "$f2" 2>/dev/null || echo 0) ))
        done
        confirm_heavy "assemble a bootable macOS image (recovery system + payload in one HFS+ volume)" \
            "payload $(humansize "$est") · the assembled image is bigger · output: $out" || return 1
    fi

    # 1. the recovery system, unwrapped from the .dmg. What comes out is a
    #    GPT DISK image (Apple ships a whole disk, not a bare volume), so the
    #    HFS+ volume lives inside the Apple partition — see partoff for where.
    local raw="$src/.recovery.raw"
    [[ -s "$raw" ]] || python3 "$(macimg_script)" dmg2raw "$src/BaseSystem.dmg" "$raw" >&2 || return 1
    local part_line raw_off=0 raw_lim=0
    part_line=$(python3 "$(macimg_script)" partoff "$raw" 2>/dev/null | head -1)
    raw_off="${part_line%% *}"
    raw_lim="${part_line##* }"
    [[ "$raw_off" =~ ^[0-9]+$ ]] || raw_off=0
    [[ "$raw_lim" =~ ^[0-9]+$ ]] || raw_lim=0
    # a size that does not outgrow the offset cannot be a partition size
    (( raw_lim <= raw_off )) && raw_lim=0

    # 2. a fresh HFS+ volume, big enough for the recovery system AND the payload
    local payload=0 f
    for f in "$src/InstallESD.dmg" "$src/BaseSystem.dmg" "$src/AppleDiagnostics.dmg"; do
        [[ -f "$f" ]] && payload=$(( payload + $(stat -c %s -- "$f" 2>/dev/null || echo 0) ))
    done
    local vol="$src/.volume.hfs"
    local vol_bytes=$(( $(stat -c %s -- "$raw" 2>/dev/null || echo 0) + payload + 1073741824 ))
    # Round up to whole MiB. mkfs.hfsplus sizes the volume in allocation
    # blocks and writes the backup volume header at the VOLUME's end, while
    # the kernel looks for it at the end of the DEVICE it was handed — any
    # slack between the two is the same "invalid secondary volume header"
    # trap the recovery image just fell into.
    vol_bytes=$(( (vol_bytes + 1048575) / 1048576 * 1048576 ))
    # The volume is copied INTO the image, so both exist for a moment — on a
    # disk that just managed to hold Apple's several-GB media that is the
    # difference between finishing and dying with "No space left on device"
    # halfway through a build. Say it before doing the work, and point at
    # the knob that moves the cache somewhere roomier.
    local free
    free=$(df -PB1 -- "$(dirname -- "$out")" 2>/dev/null | awk 'NR==2{print $4}')
    [[ "$free" =~ ^[0-9]+$ ]] || free=0
    if (( free > 0 && free < vol_bytes )); then
        warn "macos: only $(humansize "$free") free next to $(basename "$out") — the build needs at least $(humansize "$vol_bytes")"
        warn "  move the cache to a roomier disk: BOOTABLEZ_MACOS_DIR=/mnt/data/bootablez ./bootablez --macos-build <version>"
    fi
    rm -f "$vol"
    truncate -s "$vol_bytes" "$vol"
    # -J is what makes this "Mac OS Extended (Journaled)" rather than plain
    # "Mac OS Extended" — without it the volume is unjournaled, which is not
    # what an installer stick is supposed to be. hfsprogs' option string is
    # "G:J:D:M:N:PU:hswb:c:i:n:v:", so J takes a REQUIRED argument: a bare
    # -J would swallow the next flag instead. The size is given attached and
    # in the documented "64M" form (the man page's own example).
    mkfs.hfsplus -v "$volname" -J64M "$vol" \
        || { warn "macos: mkfs.hfsplus failed (volume name: $volname, -J64M)"; return 1; }

    # 3. copy the recovery system in, then drop the payload where the
    #    installer looks for it
    local mnt_base="$src/.mnt-base" mnt_out="$src/.mnt-out"
    mkdir -p "$mnt_base" "$mnt_out"
    # _abort <message> — let go of the mounts, then give up. The image would
    # otherwise be laid out, dd-ed and byte-verified while holding nothing
    # that boots: a silent copy failure is the one failure mode this tool
    # must never have.
    _macos_build_abort() {
        sudo_run umount "$mnt_out" 2>/dev/null
        sudo_run umount "$mnt_base" 2>/dev/null
        sudo_run rm -rf "$mnt_base" "$mnt_out"
        warn "macos: $1"
        return 1
    }
    # _macos_build_why <mountpoint> <cp-log> — say WHY nothing landed, not
    # just THAT nothing landed. Captured while the volume is still mounted:
    # _macos_build_abort above unmounts and deletes both mount points, so
    # anything gathered after it would be gone.
    _macos_build_why() {
        local m="$1" log="$2" opts free top
        if [[ -s "$log" ]]; then
            printf '  %scp said:%s\n' "${C_DIM}" "${C_RESET}"
            tail -6 "$log" | sed 's/^/    /'
        fi
        # a read-only mount is the failure that looks most like a bad copy:
        # cp simply cannot write, and its error used to go to /dev/null
        opts=$(awk -v d="$m" '$2==d {print $4}' /proc/mounts 2>/dev/null | head -1)
        printf '  %smounted as:%s %s\n' "${C_DIM}" "${C_RESET}" "${opts:-not in /proc/mounts}"
        # read-only is the failure that most looks like a bad copy: cp
        # cannot write a single byte and its error used to be discarded
        if [[ ",${opts:-}," == *,ro,* ]]; then
            printf '  %s%sMOUNTED READ-ONLY — cp could not write anything%s\n' "${C_RED}" "" "${C_RESET}"
            printf '  %sthe kernel reason is in the log: %ssudo dmesg | tail -5\n' "${C_DIM}" "${C_RESET}"
        fi
        free=$(df -h "$m" 2>/dev/null | awk 'NR==2{print $4" free of "$2}')
        printf '  %sspace on it:%s %s\n' "${C_DIM}" "${C_RESET}" "${free:-unknown}"
        top=$(sudo_run ls -A "$m" 2>/dev/null | head -12 | tr '\n' ' ')
        printf '  %stop level:%s %s\n' "${C_DIM}" "${C_RESET}" "${top:-EMPTY}"
    }
    # A previous failed attempt leaves the image attached to a loop device,
    # and mount refuses to overlap one ("overlapping loop device exists").
    # Release any loop still holding this file first — they are read-only and
    # nothing is mounted on them, or losetup -d would refuse with EBUSY.
    local stale l
    stale=$(sudo_run losetup -j "$raw" -O NAME -n 2>/dev/null)
    for l in $stale; do
        info "releasing a stale loop device from an earlier attempt: $l"
        sudo_run losetup -d "$l" 2>/dev/null || true
    done

    # Mount the recovery volume. The type is named explicitly (blkid sees a
    # GPT table here and would otherwise have nothing to detect), the offset
    # points at the Apple HFS+ partition, and the SIZELIMIT is what actually
    # makes it mount: Apple's image runs ~134 MB past the partition, the
    # kernel reads the backup volume header at the end of the device it was
    # handed, and a device that overhangs the volume makes it read zeros and
    # reject the whole thing with "invalid secondary volume header".
    local base_opts="loop,ro"
    (( raw_off > 0 )) && base_opts="$base_opts,offset=$raw_off"
    (( raw_lim > 0 )) && base_opts="$base_opts,sizelimit=$raw_lim"
    if ! sudo_run mount -t hfsplus -o "$base_opts" "$raw" "$mnt_base"; then
        local pttype
        pttype=$(blkid -p -o value -s PTTYPE "$raw" 2>/dev/null)
        warn "macos: could not mount the recovery volume (offset ${raw_off} bytes, size ${raw_lim:-whole image}${pttype:+, image is a $pttype table})"
        warn "  the kernel's reason is in the log: sudo dmesg | tail -5"
        return 1
    fi
    # Linux's hfsplus driver will not WRITE through a journal it does not
    # implement:
    #   "write access to a journaled filesystem is not supported, use the
    #    force option at your own risk, mounting read-only."
    # So the journaled volume we just asked for ("Mac OS Extended
    # (Journaled)") mounted ro, cp could not write a single byte, and the
    # build died with "no boot.efi". Read the header's own JOURNALED bit
    # (bit 13 — include/linux/hfs_common.h) and pass force only then: the
    # kernel then writes the metadata directly instead of through a journal
    # it has no code for, and macOS still sees a clean journaled volume.
    local vol_attr=""
    vol_attr=$(python3 - "$vol" <<'PY' 2>/dev/null
import struct, sys
try:
    with open(sys.argv[1], 'rb') as f:
        f.seek(1024); h = f.read(8)
    print(struct.unpack('>I', h[4:8])[0])
except Exception:
    print('')
PY
)
    local -a out_opts=()
    if [[ "$vol_attr" =~ ^[0-9]+$ ]] && (( vol_attr & (1 << 13) )); then
        info "macos: journaled volume — mounting it with force (Linux hfsplus cannot write through a journal)"
        out_opts=(-o force)
    fi
    sudo_run mount -t hfsplus "${out_opts[@]}" "$vol" "$mnt_out" || {
        sudo_run umount "$mnt_base"; warn "macos: could not mount the HFS+ volume"; return 1; }
    # Which side is broken? A source mount that comes up EMPTY looks exactly
    # like a failed copy, and the old code could not tell them apart — it
    # threw cp's errors at /dev/null and then reported "no boot.efi" either
    # way. Ask the source first, keep cp's output, retry once with tar, and
    # print the reason when nothing landed.
    if ! sudo_run find "$mnt_base" -iname boot.efi -print -quit 2>/dev/null | grep -q .; then
        local src_top
        src_top=$(sudo_run ls -A "$mnt_base" 2>/dev/null | head -12 | tr '\n' ' ')
        _macos_build_abort "the recovery volume mounted but holds no boot.efi — nothing to copy"
        printf "  ${C_DIM}it actually contains: %s${C_RESET}\n" "${src_top:-EMPTY}"
        return 1
    fi

    local cplog
    cplog=$(mktemp "${TMPDIR:-/tmp}/bootablez-cp.XXXXXX") || cplog="/dev/null"
    sudo_run cp -rT --no-preserve=xattr,ownership "$mnt_base/." "$mnt_out/" 2>"$cplog" || true

    if ! sudo_run find "$mnt_out" -iname boot.efi -print -quit 2>/dev/null | grep -q .; then
        # cp gives up partway through some HFS+ trees; a tar pipeline moves
        # the same bytes without cp's per-file decisions. A rebuild costs
        # minutes, so try once more before calling it failed.
        info "macos: cp left the volume incomplete — retrying the copy with tar"
        sudo_run tar -C "$mnt_base" -cf - . 2>>"$cplog" | sudo_run tar -C "$mnt_out" -xf - 2>>"$cplog" || true
    fi

    if ! sudo_run find "$mnt_out" -iname boot.efi -print -quit 2>/dev/null | grep -q .; then
        local why
        why=$(_macos_build_why "$mnt_out" "$cplog")
        _macos_build_abort "the recovery system did not land in the volume (no boot.efi) — the stick would not boot"
        [[ -n "$why" ]] && printf '%s\n' "$why"
        return 1
    fi
    rm -f "$cplog" 2>/dev/null

    # 10.13 calls it "Install macOS High Sierra.app", older releases
    # "Install OS X ….app" — match both, or the payload has nowhere to go
    local app payload_dst=""
    app=$(sudo_run find "$mnt_out" -maxdepth 1 \
            \( -name 'Install macOS *.app' -o -name 'Install OS X *.app' \) -print -quit 2>/dev/null)
    if [[ -z "$app" ]]; then
        _macos_build_abort "no installer app in the recovery volume — there would be nothing to run on the Mac"
        return 1
    fi
    sudo_run mkdir -p "$app/Contents/SharedSupport"
    sudo_run cp "$src/InstallESD.dmg" "$src/BaseSystem.dmg" \
          "$src/BaseSystem.chunklist" "$src/InstallInfo.plist" \
          "$src/AppleDiagnostics.dmg" "$app/Contents/SharedSupport/" 2>/dev/null || true
    payload_dst="$app/Contents/SharedSupport/InstallESD.dmg"
    # ask root: the copy ran as root and the mode bits are not guaranteed
    if (( $(sudo_run stat -c %s -- "$payload_dst" 2>/dev/null || echo 0) == 0 )); then
        _macos_build_abort "the payload (InstallESD.dmg) did not reach SharedSupport — the install could not run"
        return 1
    fi
    # Bless the volume — the one thing a copy can never carry.
    #
    # Apple's createinstallmedia runs bless(8), which writes the CNID of the
    # system folder holding boot.efi into finderInfo[0] of the VOLUME HEADER.
    # That is volume metadata, not a file, so cp transfers none of it: an
    # assembled volume keeps finderInfo[0] = 0 while Apple's own BaseSystem
    # reads 34, and a Mac handed a volume full of boot files with no blessing
    # answers with the prohibitory sign and stops.
    #
    # The folder is not guessed. The source volume is mounted right here, so
    # take ITS header's CNID, find which candidate path actually owns that
    # CNID, and resolve the same path in the destination.
    local bless_src bless_path="" bless_cnid=0 cand cn
    bless_src=$(python3 - "$raw" "$raw_off" <<'PY' 2>/dev/null
import struct, sys
try:
    with open(sys.argv[1], 'rb') as f:
        f.seek(int(sys.argv[2]) + 1024 + 80)
        print(struct.unpack('>I', f.read(4))[0])
except Exception:
    print(0)
PY
)
    if [[ "$bless_src" =~ ^[0-9]+$ ]] && (( bless_src > 16 )); then
        for cand in "/System/Library/CoreServices" "/System/Library" "/System" \
                    "/Applications" "/Install macOS High Sierra.app" "/"; do
            [[ -e "$mnt_base$cand" ]] || continue
            cn=$(sudo_run stat -c %i -- "$mnt_base$cand" 2>/dev/null)
            if [[ "$cn" == "$bless_src" ]]; then bless_path="$cand"; break; fi
        done
    fi
    [[ -n "$bless_path" ]] || bless_path="/System/Library/CoreServices"
    bless_cnid=$(sudo_run stat -c %i -- "$mnt_out$bless_path" 2>/dev/null || echo 0)
    [[ "$bless_cnid" =~ ^[0-9]+$ ]] || bless_cnid=0

    sudo_run umount "$mnt_out"
    sudo_run umount "$mnt_base"
    sudo_run rm -rf "$mnt_base" "$mnt_out"

    # Write it back only now: the kernel rewrites the whole volume header on
    # unmount, so patching before that would simply be undone. This edits the
    # volume file directly — the layout step dd's it into the image next.
    if (( bless_cnid > 16 )); then
        info "macos: blessing $bless_path (finderInfo[0] = $bless_cnid)"
        python3 - "$vol" "$bless_cnid" <<'PY'
import struct, sys
path, cnid = sys.argv[1], int(sys.argv[2])
with open(path, 'r+b') as f:
    f.seek(1024 + 80)
    old = struct.unpack('>I', f.read(4))[0]
    f.seek(1024 + 80)
    f.write(struct.pack('>I', cnid))
    f.flush()
print(f'  volume header finderInfo[0]: {old} -> {cnid}')
PY
    else
        warn "macos: could not resolve the blessed folder — without it the Mac will not boot this volume"
        return 1
    fi

    # the unwrapped recovery volume has been copied into the new one — it
    # only served to build it, and it is a gigabyte the disk gets back
    rm -f "$raw"

    # 4. lay the volume into a GPT disk image, as the single Apple HFS+ partition
    # The payload is inside the volume now too. If the disk cannot hold the
    # image AND its cached copy of the payload at the same time, the cached
    # copy is the one to lose — it can always be downloaded again, and the
    # image cannot be finished any other way.
    free=$(df -PB1 -- "$(dirname -- "$out")" 2>/dev/null | awk 'NR==2{print $4}')
    [[ "$free" =~ ^[0-9]+$ ]] || free=0
    if (( free > 0 && free < vol_bytes )); then
        info "macos: freeing cache space — the payload now lives inside the image"
        rm -f "$src/InstallESD.dmg" "$src/InstallESDDmg.pkg"
    fi
    rm -f "$out"
    # The partition must be EXACTLY the volume. sfdisk's "auto" layout sizes
    # it to fill the disk, and with the disk larger than the volume the
    # kernel would hunt for the backup volume header past its real end — the
    # same trap as the recovery image, one layer down. Start at 1 MiB (GPT
    # needs room for its own tables), size it to the volume, leave 1 MiB for
    # the backup GPT.
    local gpt_start=2048                       # sectors → 1 MiB
    local vol_secs=$(( vol_bytes / 512 ))
    truncate -s "$(( (gpt_start + vol_secs + 2048) * 512 ))" "$out"
    printf 'start=%d, size=%d, type=48465300-0000-11AA-AA11-00306543ECAC\n' \
        "$gpt_start" "$vol_secs" | sfdisk --quiet --label=gpt "$out" 2>/dev/null
    # Read the table back from `sfdisk -d`, which prints "start=2048, size=…".
    # `sfdisk -l -o Start` was the wrong tool: it prints a six-line banner and
    # a "Start" column header BEFORE the value, so `sed -n 2p` picked up
    # "Units: sectors of 1 * 512 = 512 bytes" and every build died here.
    local pstart psize
    pstart=$(sfdisk -d "$out" 2>/dev/null | sed -n 's/^.*: start=[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)
    psize=$(sfdisk -d "$out" 2>/dev/null | sed -n 's/^.*start=[ ]*[0-9][0-9]*,[ ]*size=[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)
    if [[ "$pstart" != "$gpt_start" || "$psize" != "$vol_secs" ]]; then
        warn "macos: could not lay out the image (partition start=${pstart:-none} size=${psize:-none}, wanted $gpt_start/$vol_secs)"
        return 1
    fi
    dd if="$vol" of="$out" bs=512 seek="$gpt_start" conv=notrunc,sparse status=none

    # The last word before this image is called done: BOTH volume headers
    # must be where every reader looks for them — primary at the partition
    # start +1024, backup at the partition end −1024. A header missing here
    # would still dd cleanly, still verify byte-for-byte, and boot nothing.
    local hdrs sig_p sig_b
    hdrs=$(python3 - "$out" "$(( gpt_start * 512 ))" "$(( vol_secs * 512 ))" <<'PY'
import sys
path, start, size = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, 'rb') as f:
    f.seek(start + 1024)
    primary = f.read(2).hex()
    f.seek(start + size - 1024)
    backup = f.read(2).hex()
print(primary, backup)
PY
)
    read -r sig_p sig_b <<< "$hdrs"
    case "$sig_p:$sig_b" in
        482b:482b|4858:4858) ;;      # H+ or HX (case-sensitive HFSX)
        *)
            warn "macos: the assembled image is missing a volume header (primary=${sig_p:-?} backup=${sig_b:-?})"
            return 1 ;;
    esac
    # the volume has been laid into the image — the working copy is not
    # needed any more (a rebuild re-copies it from BaseSystem.dmg)
    rm -f "$vol"
    return 0
}

# macos_brief → the short version, shown on a bare `bootablez` run so the
# macOS route is discoverable without knowing any flags
# macos_verify_stick <device> — read the stick back and check the things a
# Mac actually looks for when it starts up.
#
# A byte-identical copy of a BAD image is still a bad stick, and an Apple
# HFS+ partition on its own proves nothing: the stick that came back
# "damaged" from the Mac had a perfectly healthy HFS+ volume in it. So this
# checks the structure (GUID map, journaled HFS+), the name the volume will
# show as in the Startup Manager, and the real files — installer app, its
# payload, and the boot loader. Returns non-zero when a required check fails.
#
# Needs root (it mounts read-only); the caller runs ensure_sudo first.
# macos_diagnose [device] — one run that says what to do next.
#
# The loop this replaces was done by hand: is there an image, is it blessed
# and journaled, did the last write cover it, is the stick reading 0 B (the
# previous run EJECTED it — an ejected stick reports no size until it is
# physically reseated), and do the bytes actually match. Each answer picks a
# different next step, so it ends with the ONE command to run — or with
# "nothing to do, boot it". Read-only apart from the byte compare.
macos_diagnose() {
    local dev="${1:-}"
    [[ -n "$dev" && "$dev" != /dev/* ]] && dev="/dev/$dev"
    section "DIAGNOSE · macOS INSTALLER USB"
    local dothis="" img pstart vh attr fc fo bless isize=0

    # ── the image ────────────────────────────────────────────────
    img=$(ls -t "$(macos_dir)"/*/macos-*.img 2>/dev/null | head -1)
    if [[ -z "$img" ]]; then
        printf "    ${C_RED}✗${C_RESET} %-16s none assembled yet\n" "image"
        dothis="$SCRIPT_DIR/bootablez --macos-build 10.13 --device ${dev:-/dev/sdX} --verify"
    else
        isize=$(stat -c %s -- "$img" 2>/dev/null || echo 0)
        printf "    ${C_GREEN}✓${C_RESET} %-16s %s · %s · built %s\n" \
            "image" "$(basename -- "$img")" "$(humansize "$isize")" \
            "$(stat -c '%y' -- "$img" 2>/dev/null | cut -c1-16)"

        pstart=$(sfdisk -d "$img" 2>/dev/null | sed -n 's/^.*: start=[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)
        [[ "$pstart" =~ ^[0-9]+$ ]] || pstart=2048
        vh=$(python3 - "$img" "$pstart" <<'PY' 2>/dev/null
import struct, sys
try:
    with open(sys.argv[1], 'rb') as f:
        f.seek(int(sys.argv[2]) * 512 + 1024)
        h = f.read(88)
    attr = struct.unpack('>I', h[4:8])[0]
    fc, fo = struct.unpack('>II', h[32:40])
    bless = struct.unpack('>I', h[80:84])[0]
    print(attr, fc, fo, bless)
except Exception:
    print('0 0 0 0')
PY
)
        read -r attr fc fo bless <<< "$vh"
        [[ "$attr" =~ ^[0-9]+$ ]] || attr=0
        [[ "$fc" =~ ^[0-9]+$ ]] || fc=0
        [[ "$bless" =~ ^[0-9]+$ ]] || bless=0

        if (( attr & (1 << 13) )); then
            printf "    ${C_GREEN}✓${C_RESET} %-16s Mac OS Extended (Journaled)\n" "format"
        else
            printf "    ${C_YELLOW}!${C_RESET} %-16s NOT journaled — an installer must be\n" "format"
            dothis="$SCRIPT_DIR/bootablez --macos-build 10.13 --device ${dev:-/dev/sdX} --verify"
        fi
        if (( bless > 16 )); then
            printf "    ${C_GREEN}✓${C_RESET} %-16s finderInfo[0] = %s — the Mac can start from it\n" "blessed" "$bless"
        else
            printf "    ${C_RED}✗${C_RESET} %-16s finderInfo[0] = 0 — the Mac answers with the prohibitory sign\n" "blessed"
            dothis="$SCRIPT_DIR/bootablez --macos-build 10.13 --device ${dev:-/dev/sdX} --verify"
        fi
        if (( fc >= 10000 )); then
            printf "    ${C_GREEN}✓${C_RESET} %-16s %s files / %s folders\n" "contents" "$fc" "$fo"
        else
            printf "    ${C_RED}✗${C_RESET} %-16s only %s files — recovery only, no payload\n" "contents" "$fc"
            dothis="$SCRIPT_DIR/bootablez --macos-build 10.13 --device ${dev:-/dev/sdX} --verify"
        fi
    fi

    # ── the last write ───────────────────────────────────────────
    local when bytes
    when=$(tail -1 "$WRITE_HISTORY" 2>/dev/null | cut -f1)
    bytes=$(tail -1 "$WRITE_HISTORY" 2>/dev/null | cut -f4)
    if [[ "$when" =~ ^[0-9]+$ && "$bytes" =~ ^[0-9]+$ ]] && (( bytes > 0 )); then
        printf "    ${C_GREEN}✓${C_RESET} %-16s %s · %s written\n" "last write" \
            "$(date -d "@$when" '+%m-%d %H:%M' 2>/dev/null)" "$(humansize "$bytes")"
        if [[ -n "$img" ]] && (( isize > 0 && bytes < isize )); then
            printf "    ${C_RED}✗${C_RESET} %-16s the last write never reached the end of the image\n" "coverage"
            dothis="$SCRIPT_DIR/bootablez --iso $img --device ${dev:-/dev/sdX} --verify"
        fi
    else
        printf "    ${C_YELLOW}!${C_RESET} %-16s nothing recorded yet\n" "last write"
    fi

    # ── the stick ────────────────────────────────────────────────
    if [[ -z "$dev" ]]; then
        (( ${#CAND[@]} == 1 )) && dev="${CAND[0]}"
    fi
    if [[ -z "$dev" ]]; then
        # A stick that reads 0 B never reaches CAND, so the common case — the
        # previous run ejected it — would otherwise just say "pass --device".
        if (( USB_SEEN )); then
            printf "    ${C_RED}✗${C_RESET} %-16s attached but unusable (it reads 0 B)\n" "stick"
            printf "      ${C_DIM}the last run EJECTED it; an ejected stick reports 0 B until it is reseated${C_RESET}\n"
            printf "\n  ${C_BOLD}DO THIS:${C_RESET} unplug it, plug it back in, then run:\n"
            printf "    ${C_BOLD}%s --diagnose${C_RESET}\n" "$SCRIPT_DIR/bootablez"
        else
            printf "    ${C_YELLOW}!${C_RESET} %-16s pass --device /dev/sdX\n" "stick"
            printf "\n  ${C_BOLD}DO THIS:${C_RESET} ${C_BOLD}%s --diagnose --device /dev/sdX${C_RESET}\n" "$SCRIPT_DIR/bootablez"
        fi
        return 0
    fi

    local size label lab=""
    size=$(lsblk1 -dbno SIZE "$dev" 2>/dev/null)
    # NOT lsblk1: that helper strips ALL whitespace, so a label of
    # "Install macOS High Sierra" came back as "InstallmacOSHighSierra" and
    # could never be matched against anything.
    label=$(lsblk -dn -o LABEL "$dev" 2>/dev/null | head -1)
    if [[ -z "$size" || "$size" -eq 0 ]]; then
        printf "    ${C_RED}✗${C_RESET} %-16s reads 0 B — the kernel has the node, not the medium\n" "$dev"
        printf "      ${C_DIM}the last run EJECTED it; an ejected stick reports 0 B until it is reseated${C_RESET}\n"
        printf "\n  ${C_BOLD}DO THIS:${C_RESET} unplug $dev, plug it back in, then run:\n"
        printf "    ${C_BOLD}%s --diagnose --device %s${C_RESET}\n" "$SCRIPT_DIR/bootablez" "$dev"
        return 0
    fi
    [[ -n "$label" ]] && lab=" · \"$label\""
    printf "    ${C_GREEN}✓${C_RESET} %-16s %s%s\n" "$dev" "$(humansize "$size")" "$lab"

    # ── do the bytes actually match? ─────────────────────────────
    if [[ -z "$img" ]]; then
        printf "\n  ${C_BOLD}DO THIS:${C_RESET} ${C_BOLD}%s${C_RESET}\n" "$dothis"
        return 0
    fi
    ISO="$img"
    ISO_SIZE="$isize"

    # Root is only needed for the compare, and a diagnose must not abort —
    # or worse, claim it "refused to write" something it was never going to
    # write. Report the half it could check and say how to get the rest.
    local can_root=0
    if (( EUID == 0 )) || sudo -n true 2>/dev/null; then
        can_root=1
    elif (( INTERACTIVE )); then
        printf "  ${C_DIM}reading the stick needs root — your password next${C_RESET}\n"
        sudo -v 2>/dev/null && can_root=1
    fi
    if (( ! can_root )); then
        printf "    ${C_YELLOW}!${C_RESET} %-16s skipped — needs root; run this in a terminal\n" "byte compare"
        if [[ -n "$dothis" ]]; then
            printf "\n  ${C_BOLD}DO THIS:${C_RESET} ${C_BOLD}%s${C_RESET}\n" "$dothis"
        else
            printf "\n  ${C_DIM}the checks above all passed — re-run with sudo to compare the bytes${C_RESET}\n"
        fi
        return 0
    fi

    flush_target_cache "$dev"
    quick_verify "$ISO" "$dev"

    if (( VERIFIED )); then
        printf "\n  ${C_GREEN}${C_BOLD}READY TO BOOT${C_RESET} — $dev holds a blessed, journaled installer\n"
        printf "    take it to the Mac and hold ${C_BOLD}Option (⌥)${C_RESET} while powering on,\n"
        printf "    then pick ${C_BOLD}Install macOS High Sierra${C_RESET}\n"
        return 0
    fi
    dothis="$SCRIPT_DIR/bootablez --iso $img --device $dev --verify"
    printf "\n  ${C_BOLD}DO THIS:${C_RESET} ${C_BOLD}%s${C_RESET}\n" "$dothis"
    return 1
}

macos_verify_stick() {
    local dev="$1"
    [[ -b "$dev" ]] || return 0

    local part="" line name fs pt label=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        [[ "$(field "$line" TYPE)" == "part" ]] || continue
        fs=$(field "$line" FSTYPE); pt=$(field "$line" PARTTYPENAME)
        if [[ "$fs" == "hfsplus" || "$pt" == *Apple* || "$pt" == *HFS* ]]; then
            name=$(field "$line" NAME); label=$(field "$line" LABEL)
            part="/dev/$name"
            break
        fi
    done < <(lsblk -nP -o NAME,FSTYPE,LABEL,TYPE,PARTTYPENAME "$dev" 2>/dev/null)

    # not a macOS stick — nothing here to say, and no reason to mount it
    [[ -n "$part" ]] || return 0

    section "VERIFY · macOS INSTALLER CONTENTS"
    printf "  ${C_DIM}%s — read back after the write, the way the Mac will read it${C_RESET}\n" "$dev"
    local bad=0

    # 1. GUID partition map
    local pttype
    pttype=$(lsblk1 -dn -o PTTYPE "$dev" 2>/dev/null)
    if [[ "$pttype" == "gpt" ]]; then
        printf "    ${C_GREEN}✓${C_RESET} %-24s %s\n" "GUID partition map" "gpt"
    else
        printf "    ${C_RED}✗${C_RESET} %-24s %s — an installer stick must be GUID\n" "GUID partition map" "${pttype:-unreadable}"
        bad=1
    fi

    # 2. Mac OS Extended (Journaled), read from the volume header itself.
    #    HFSPLUS_VOL_JOURNALED is (1 << 13) — include/linux/hfs_common.h.
    #    Without -J the build produced plain "Mac OS Extended", which is not
    #    the format an installer stick is supposed to carry.
    local vh sig attr
    vh=$(sudo_run python3 - "$part" <<'PY' 2>/dev/null
import struct, sys
try:
    with open(sys.argv[1], 'rb') as f:
        f.seek(1024); h = f.read(8)
    print(h[0:2].decode('latin1', 'replace'), struct.unpack('>I', h[4:8])[0])
except Exception:
    print('? 0')
PY
)
    sig="${vh%% *}"; attr="${vh##* }"
    [[ "$attr" =~ ^[0-9]+$ ]] || attr=0
    if [[ -z "$vh" ]]; then
        # An EMPTY answer means the read never happened (no root, sudo
        # declined). Printing "no HFS+ volume header" blamed the stick for a
        # check that never ran — which is exactly how a good stick came back
        # as broken.
        printf "    ${C_YELLOW}!${C_RESET} %-24s could not read the volume header — this check did not run\n" "filesystem"
        bad=1
    elif [[ "$sig" == "H+" || "$sig" == "HX" ]]; then
        if (( attr & (1 << 13) )); then
            printf "    ${C_GREEN}✓${C_RESET} %-24s %s\n" "filesystem" "Mac OS Extended (Journaled)"
        else
            printf "    ${C_RED}✗${C_RESET} %-24s Mac OS Extended, NOT journaled\n" "filesystem"
            bad=1
        fi
    else
        printf "    ${C_RED}✗${C_RESET} %-24s no HFS+ volume header (signature '%s')\n" "filesystem" "$sig"
        bad=1
    fi

    # 3. the name the Startup Manager will show
    label=$(lsblk -dn -o LABEL "$part" 2>/dev/null | head -1)
    if [[ "$label" == Install* ]]; then
        printf "    ${C_GREEN}✓${C_RESET} %-24s %s\n" "volume name" "$label"
    elif [[ -n "$label" ]]; then
        printf "    ${C_YELLOW}!${C_RESET} %-24s \"%s\" — Apple's media is named after the installer\n" "volume name" "$label"
    else
        printf "    ${C_YELLOW}!${C_RESET} %-24s (no label)\n" "volume name"
    fi

    # 4. the files themselves
    local mnt app psz bootf bs
    # the desktop auto-mounts the stick the moment it appears; release that
    # first or the read-only mount below fails with "already mounted"
    local mo
    while IFS= read -r mo; do
        [[ -n "$mo" && "$mo" != "/" ]] || continue
        sudo_run umount "$mo" 2>/dev/null || true
    done < <(lsblk -ln -o MOUNTPOINT "$part" 2>/dev/null)

    mnt=$(mktemp -d "${TMPDIR:-/tmp}/bootablez-mverify.XXXXXX") || return 1
    if ! sudo_run mount -t hfsplus -o ro "$part" "$mnt" 2>/dev/null; then
        printf "    ${C_RED}✗${C_RESET} %-24s could not mount read-only — contents unchecked\n" "installer files"
        sudo_run rmdir "$mnt" 2>/dev/null
        bad=1
    else
        app=$(sudo_run find "$mnt" -maxdepth 1 -name 'Install *.app' -print -quit 2>/dev/null)
        if [[ -n "$app" ]]; then
            printf "    ${C_GREEN}✓${C_RESET} %-24s %s\n" "installer app" "$(basename -- "$app")"
        else
            printf "    ${C_RED}✗${C_RESET} %-24s no \"Install *.app\" at the volume root\n" "installer app"
            bad=1
        fi

        psz=0
        [[ -n "$app" ]] && psz=$(sudo_run stat -c %s -- "$app/Contents/SharedSupport/InstallESD.dmg" 2>/dev/null || echo 0)
        [[ "$psz" =~ ^[0-9]+$ ]] || psz=0
        if (( psz >= 4000000000 )); then
            printf "    ${C_GREEN}✓${C_RESET} %-24s %s (the OS payload)\n" "payload" "$(humansize "$psz")"
        elif (( psz > 0 )); then
            printf "    ${C_RED}✗${C_RESET} %-24s only %s — a short payload is what comes up as \"damaged\"\n" "payload" "$(humansize "$psz")"
            bad=1
        else
            printf "    ${C_RED}✗${C_RESET} %-24s missing — the installer has nothing to install\n" "installer app payload"
            bad=1
        fi

        bs=0
        [[ -n "$app" ]] && bs=$(sudo_run stat -c %s -- "$app/Contents/SharedSupport/BaseSystem.dmg" 2>/dev/null || echo 0)
        [[ "$bs" =~ ^[0-9]+$ ]] || bs=0
        if (( bs > 0 )); then
            printf "    ${C_GREEN}✓${C_RESET} %-24s %s\n" "recovery image" "$(humansize "$bs")"
        else
            printf "    ${C_YELLOW}!${C_RESET} %-24s BaseSystem.dmg not in SharedSupport (network install only)\n" "recovery image"
        fi

        bootf="$mnt/System/Library/CoreServices/boot.efi"
        if sudo_run test -s "$bootf" 2>/dev/null; then
            printf "    ${C_GREEN}✓${C_RESET} %-24s System/Library/CoreServices/boot.efi\n" "boot loader"
        else
            printf "    ${C_RED}✗${C_RESET} %-24s boot.efi missing — nothing to start from\n" "boot loader"
            bad=1
        fi

        sudo_run umount "$mnt" 2>/dev/null
        sudo_run rmdir "$mnt" 2>/dev/null
    fi

    printf "\n"
    if (( bad )); then
        printf "  ${C_RED}${C_BOLD}NOT A USABLE INSTALLER YET${C_RESET} — the checks above say what is missing\n"
        return 1
    fi
    ok "everything a Mac looks for is on $dev"

    # the last step of the checklist: prove it to yourself BEFORE the reboot
    printf "\n  ${C_BOLD}BEFORE YOU HOLD OPTION${C_RESET}\n"
    printf "    ${C_DIM}· the volume is named ${C_BOLD}%s${C_RESET}${C_DIM} — on the Mac it shows as /Volumes/%s${C_RESET}\n" "$label" "$label"
    printf "    ${C_DIM}· prove the installer is there before you reboot:${C_RESET}\n"
    printf "      ${C_DIM}ls \"/Volumes/%s/%s.app/Contents/SharedSupport\"${C_RESET}\n" "$label" "$label"
    printf "    ${C_DIM}· then hold ${C_BOLD}Option (⌥)${C_RESET}${C_DIM} while powering on and pick that volume${C_RESET}\n"
    printf "    ${C_DIM}· if macOS still says the installer is damaged, re-run this check and${C_RESET}\n"
    printf "      ${C_DIM}rebuild with: ${C_BOLD}./bootablez --macos-build 10.13 --device %s${C_RESET}\n" "$dev"
    return 0
}

macos_brief() {
    section "MACOS INSTALLER MEDIA"
    printf "  ${C_DIM}Apple's installers are not ISO files. A .dmg is a UDIF${C_RESET}\n"
    printf "  ${C_DIM}container around a disk image — dd-ing it to a stick gives${C_RESET}\n"
    printf "  ${C_DIM}a stick that will not boot. bootablez unwraps it for you.${C_RESET}\n"
    printf "\n"
    printf "  ${C_BOLD}--macos-list${C_RESET}          ${C_DIM}what macOS versions Apple's catalog still offers${C_RESET}\n"
    printf "  ${C_BOLD}--macos-download 10.13${C_RESET}  ${C_DIM}fetch that version's installer media${C_RESET}\n"
    printf "  ${C_BOLD}--macos-build 10.13${C_RESET}    ${C_DIM}assemble a bootable offline image, then write it${C_RESET}\n"
    printf "\n"
    printf "  ${C_DIM}booting a Mac from a stick:${C_RESET}\n"
    macos_boot_help
    printf "\n"
}

# macos_boot_help → the boot keys, for a Mac keyboard and a PC one
macos_boot_help() {
    printf "  ${C_BOLD}Intel Mac:${C_RESET} hold ${C_BOLD}Option (⌥)${C_RESET} while powering on\n"
    printf "     ${C_DIM}on a PC keyboard that key is ${C_RESET}${C_BOLD}Alt${C_RESET}${C_DIM} — the one next to the space bar${C_RESET}\n"
    printf "     ${C_DIM}then pick the stick in the Startup Manager (arrow keys + Enter)${C_RESET}\n"
    printf "  ${C_BOLD}Apple Silicon:${C_RESET} hold the ${C_BOLD}Power${C_RESET} button until \"Loading startup options\"\n"
    printf "  ${C_DIM}· the volume shows up as the only external drive; pick it${C_RESET}\n"
    printf "  ${C_DIM}· 2018–2020 Intel Macs with a T2 chip refuse external boot${C_RESET}\n"
    printf "  ${C_DIM}  until Secure Boot is lowered in Recovery${C_RESET}\n"
    printf "  ${C_DIM}· ⌘R boots the Mac's OWN recovery instead of the stick — that is${C_RESET}\n"
    printf "  ${C_DIM}  the path to use if the internal disk still has a Recovery HD${C_RESET}\n"

    # The machine in front of you may not be able to boot this stick at all.
    # Saying "hold Option" on a Dell is how somebody spends an evening
    # tapping Alt for nothing — name the machine instead.
    local vendor=""
    [[ -r /sys/class/dmi/id/sys_vendor ]] && vendor=$(tr -d '\n' < /sys/class/dmi/id/sys_vendor)
    vendor=$(printf '%s' "$vendor" | sed 's/[[:space:]]*$//')
    if [[ "${vendor,,}" != *apple* ]]; then
        printf "\n  ${C_YELLOW}!${C_RESET} this machine is ${C_BOLD}%s${C_RESET} — it will not boot this stick.\n" \
            "${vendor:-not a Mac}"
        printf "    ${C_DIM}a macOS installer starts on a Mac only; a PC would need a bootloader${C_RESET}\n"
        printf "    ${C_DIM}such as OpenCore, which this tool does not build — take the stick${C_RESET}\n"
        printf "    ${C_DIM}to the Mac and hold the key above there${C_RESET}\n"
    fi
}
