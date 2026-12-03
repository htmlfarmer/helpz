#!/usr/bin/env bash
# ============================================================================
# lib/spd.sh — Serial Presence Detect (SPD) memory decoder
# ----------------------------------------------------------------------------
# Reads a DIMM's SPD EEPROM straight from sysfs — no root, no dmidecode — and
# decodes the JEDEC tables into the details people actually ask for:
#
#   type          DDR4 (also DDR3/DDR5/DDR2/LPDDR3/LPDDR4)
#   form          UDIMM / SO-DIMM / RDIMM / LRDIMM ...
#   speed         2666 MT/s  (1333 MHz clock)
#   PC design.    PC4-21300   (PC3-10600 for DDR3, PC5-... for DDR5)
#   timings       CL19-19-19-39  plus the supported CAS list
#   capacity      8192 MB per module, ranks, bus/device width, banks/rows/cols
#   identity      manufacturer (JEP-106), part number, serial, build week
#
# Byte maps cross-checked against i2c-tools' eeprom/decode-dimms (DDR2/DDR3/
# DDR4) and the JESD400-5 offsets (DDR5).  Vendor names: lib/spd_vendors.txt.
#
# Public:
#   spd_eeproms                 # readable SPD EEPROM paths, one per line
#   spd_is_spd <path>           # 0 when the EEPROM really is a DRAM module
#   spd_decode <path>           # key=value lines for that module
#   spd_field <path> <key>      # single value ("" when unknown)
# ============================================================================

SPD_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPD_VENDOR_FILE="$SPD_LIB_DIR/spd_vendors.txt"

# spd_eeproms — SPD lives at SMBus 0x50-0x57 on an i2c bus and is world
# readable through sysfs on most machines, so no sudo is needed.
spd_eeproms() {
  local d name
  for d in /sys/bus/i2c/devices/*/eeprom; do
    [[ -r "$d" ]] || continue
    name="$(basename "$(dirname "$d")")"
    # "<bus>-<addr>"; only the 0x50..0x57 SPD range, and only real DRAM
    [[ "$name" =~ ^[0-9]+-005[0-7]$ ]] || continue
    spd_is_spd "$d" || continue
    printf '%s\n' "$d"
  done
  return 0
}

# spd_is_spd <path> — cheap sanity check on the device-type key byte
spd_is_spd() {
  local f="$1" tc
  [[ -r "$f" ]] || return 1
  tc=$(od -An -tu1 -N3 -j2 -v "$f" 2>/dev/null | awk '{print $1}')
  case "$tc" in
    4|7|8|9|11|12|14|15|16|17|18|19) return 0 ;;
    *) return 1 ;;
  esac
}

# spd_field <path> <key> — one value out of spd_decode
spd_field() {
  spd_decode "$1" | awk -F= -v k="$2" '$1 == k { print substr($0, index($0, "=") + 1); exit }'
}

# spd_kv <key> <record> — one value out of an already captured spd_decode
# record (parse the whole module once instead of re-reading the EEPROM)
spd_kv() {
  awk -F= -v k="$1" '$1 == k { print substr($0, index($0, "=") + 1); exit }' <<< "$2"
}

# ---------------------------------------------------------------------------
# The decoder: od feeds decimal bytes to one awk program that owns every JEDEC
# offset, so the bash side stays a thin wrapper.
# ---------------------------------------------------------------------------
spd_decode() {
  local f="$1" bus addr
  [[ -r "$f" ]] || return 1
  bus="$(basename "$(dirname "$f")")"
  addr=$(printf '0x%x' "0x${bus##*-}" 2>/dev/null || echo "?")
  od -An -tu1 -v "$f" 2>/dev/null | awk -v VENDFILE="$SPD_VENDOR_FILE" -v BUS="$bus" -v ADDR="$addr" '
    # ---- helpers -------------------------------------------------------
    function s8(v)        { return (v >= 128) ? v - 256 : v }
    function ceil(x)      { return (x == int(x)) ? x : int(x) + 1 }
    function pow2(n,   i, p) { p = 1; for (i = 0; i < n; i++) p *= 2; return p }
    function le16(lo, hi) { return lo + hi * 256 }

    # written() — all 0x00 or all 0xFF means "field not populated"
    function written(from, to,   i, nz, nf) {
      nz = 0; nf = 0
      for (i = from; i <= to; i++) { if (b[i] != 0) nz = 1; if (b[i] != 255) nf = 1 }
      return (nz && nf)
    }
    # ascii() — JEDEC part numbers are printable ASCII, NUL terminated
    function ascii(from, to,   i, s, c) {
      s = ""
      for (i = from; i <= to; i++) {
        c = b[i]
        if (c >= 32 && c < 127) s = s sprintf("%c", c); else break
      }
      return s
    }
    function hex4(from,   i, s) {
      s = ""
      for (i = from; i < from + 4; i++) s = s sprintf("%02X", b[i])
      return s
    }
    # mfgname() — JEP-106: continuation byte (count of 0x7F) + parity code
    function mfgname(cnt, code,   cd, key) {
      if (cnt == 0 && code == 0) return ""
      if (cnt == 255 && code == 255) return ""
      cnt = cnt % 128          # bit 7 of the continuation byte carries parity
      cd = code % 128
      if (cd < 1) return ""
      key = cnt " " cd
      if (key in VEND) return VEND[key]
      return sprintf("JEDEC %02X%02X", cnt, code)
    }
    # mfgname_common() — pre-DDR3 modules spell it as a run of 0x7F at from
    function mfgname_common(from,   cnt, i) {
      cnt = 0
      for (i = from; i < from + 8 && b[i] == 127; i++) cnt++
      return mfgname(cnt, b[i])
    }
    function mfgdate(y, w,   yy, ww) {
      if (!written(y, w)) return ""
      yy = b[y]; ww = b[w]
      if (int(yy / 16) <= 9 && (yy % 16) <= 9 && int(ww / 16) <= 9 && (ww % 16) <= 9)
        return sprintf("%d%02X-W%02X", (yy >= 128 ? 19 : 20), yy, ww)
      if (yy <= 99 && ww >= 1 && ww <= 53)
        return sprintf("%d%02d-W%02d", (yy >= 80 ? 19 : 20), yy, ww)
      return sprintf("%02X-%02X", yy, ww)
    }
    # casbits() — turn the supported-CAS bitmask into a readable list
    function casbits(mask, base, step, maxbit,   i, out, sep) {
      out = ""; sep = ""
      for (i = 0; i <= maxbit; i++)
        if (int(mask / pow2(i)) % 2 == 1) { out = out sep (base + step * i); sep = "," }
      return cas_compress(out)
    }
    # cas_compress() — "10,11,12,...,23" becomes "10-23"
    function cas_compress(list,   cnt, a, i, out, sep, start, prev, cur) {
      cnt = split(list, a, ",")
      if (cnt < 2) return list
      out = ""; sep = ""; start = a[1] + 0; prev = start
      for (i = 2; i <= cnt; i++) {
        cur = a[i] + 0
        if (cur == prev + 1) { prev = cur; continue }
        out = out sep (start == prev ? start : start "-" prev); sep = ","
        start = cur; prev = cur
      }
      return out sep (start == prev ? start : start "-" prev)
    }

    # ---- JEP-106 vendor table ------------------------------------------
    function load_vendors(   line, cnt, a, i, name) {
      if (VENDFILE == "") return
      while ((getline line < VENDFILE) > 0) {
        cnt = split(line, a, " ")
        if (cnt < 3) continue
        name = a[3]
        for (i = 4; i <= cnt; i++) name = name " " a[i]
        VEND[a[1] " " a[2]] = name
      }
      close(VENDFILE)
    }

    # ---- DDR3 / LPDDR3  (JESD212) --------------------------------------
    function decode_ddr3(   ii, cap, k, tbits, ctime, ftb, mtb, taa, trcd, trp, tras, mask) {
      spd_rev = sprintf("%d.%d", int(b[1] / 16), b[1] % 16)
      form = form_ddr3(b[3])
      if ((b[9] % 16) == 0 || b[11] == 0) return
      ftb = int(b[9] / 16) / (b[9] % 16)
      mtb = b[10] / b[11]
      ctime = b[12] * mtb + s8(b[34]) * ftb / 1000
      if (ctime <= 0) return
      for (ii = 7; ii < 15; ii++)
        if (ctime > 7.5 / ii - ftb / 1000 && ctime < 7.5 / ii + ftb / 1000) { ctime = 7.5 / ii; break }
      speed = int(2 * (1000 / ctime)); clock = int(speed / 2)
      tbits = pow2((b[8] % 8) + 3); bus_bits = tbits
      pcclk = int((2 * (1000 / ctime)) * tbits / 8); pcclk -= pcclk % 100
      pc = "PC3-" pcclk

      cap = (b[4] % 16) + 28
      cap += (b[8] % 8) + 3
      cap -= (b[7] % 8) + 2
      cap -= 23
      ranks = int(b[7] / 8) % 32 + 1
      if (cap >= 0 && cap <= 31) size_mb = pow2(cap) * ranks
      dev_bits = pow2((b[7] % 8) + 2)

      taa  = b[16] * mtb + s8(b[35]) * ftb / 1000
      trcd = b[18] * mtb + s8(b[36]) * ftb / 1000
      trp  = b[20] * mtb + s8(b[37]) * ftb / 1000
      tras = ((b[21] % 16) * 256 + b[22]) * mtb
      cas  = ceil(taa / ctime) "-" ceil(trcd / ctime) "-" ceil(trp / ctime) "-" ceil(tras / ctime)

      mask = b[15] * 256 + b[14]
      cas_list = casbits(mask, 4, 1, 14)

      banks = pow2(int(b[4] / 16) % 8 + 3)
      rows  = int(b[5] / 8) % 32 + 12
      cols  = (b[5] % 8) + 9
      voltage = (b[11] % 2 ? "1.5V" : (int(b[11] / 2) % 2 ? "1.35V" : (int(b[11] / 4) % 2 ? "1.25V" : "")))

      if (written(117, 118)) mfg = mfgname(b[117], b[118])
      part = ascii(128, 145)
      if (written(122, 125)) serial = hex4(122)
      date = mfgdate(120, 121)
    }

    # ---- DDR4 / LPDDR4 / LPDDR4X  (JESD212C, Annex L) -------------------
    function decode_ddr4(   ii7, ctime, ctime_max, tbits, pcclk, sdram_width, dev_mb, die, taa, trcd, trp, tras, mask) {
      spd_rev = sprintf("%d.%d", int(b[1] / 16), b[1] % 16)
      form = form_ddr4(b[3])
      if ((b[17] % 4) != 0 || int(b[17] / 64) != 0) return
      ctime = (b[18] * 125 + s8(b[125])) / 1000
      if (ctime <= 0) return
      for (ii7 = 7; ii7 < 15; ii7++)
        if (ctime > 7.5 / ii7 - 0.001 && ctime < 7.5 / ii7 + 0.001) { ctime = 7.5 / ii7; break }
      ctime_max = (b[19] * 125 + s8(b[124])) / 1000
      speed = int(2 * (1000 / ctime)); clock = int(speed / 2)
      tbits = 8 * pow2(b[13] % 8); bus_bits = tbits
      pcclk = int((2 * (1000 / ctime)) * tbits / 8); pcclk -= pcclk % 100
      pc = "PC4-" pcclk

      sdram_width = 4 * pow2(b[12] % 8)
      ranks = int(b[12] / 8) % 8 + 1
      dev_mb = (256 * pow2(b[4] % 16)) / 8
      size_mb = dev_mb * (tbits / sdram_width) * ranks
      die = int(b[6] / 16) % 8 + 1
      if ((b[6] % 4) == 2) size_mb = size_mb * die     # 3DS stacks multiply up
      dev_bits = sdram_width

      taa  = (b[24] * 125 + s8(b[123])) / 1000
      trcd = (b[25] * 125 + s8(b[122])) / 1000
      trp  = (b[26] * 125 + s8(b[121])) / 1000
      tras = ((b[27] % 16) * 256 + b[28]) * 125 / 1000
      cas = ceil(taa / ctime - 0.025) "-" ceil(trcd / ctime - 0.025) "-" ceil(trp / ctime - 0.025) "-" ceil(tras / ctime - 0.025)

      mask = b[20] + b[21] * 256 + b[22] * 65536 + b[23] * 16777216
      cas_list = casbits(mask, (b[23] >= 128 ? 23 : 7), 1, 29)

      banks = pow2(int(b[4] / 64)) * (4 * pow2(int(b[4] / 16) % 4))
      rows  = int(b[5] / 8) % 8 + 12
      cols  = (b[5] % 8) + 9
      voltage = (b[11] % 2 ? "1.2V" : (int(b[11] / 2) % 2 ? "1.2V (endurant)" : ""))

      if (written(320, 321)) mfg = mfgname(b[320], b[321])
      part = ascii(329, 348)
      if (written(325, 328)) serial = hex4(325)
      date = mfgdate(323, 324)
    }

    # ---- DDR5  (JESD400-5) ---------------------------------------------
    function decode_ddr5(   ctime, tbits, pcclk, io, dens, die, taa, trcd, trp, tras, mask, i) {
      spd_rev = sprintf("%d.%d", int(b[1] / 16), b[1] % 16)
      form = form_ddr5(b[3])
      if (n < 240) return
      ctime = le16(b[20], b[21]) / 1000          # ps -> ns
      if (ctime <= 0) return
      speed = int(2 * (1000 / ctime)); clock = int(speed / 2)

      tbits = (b[235] % 8 == 0 ? 8 : (b[235] % 8 == 1 ? 16 : (b[235] % 8 == 2 ? 32 : 64)))
      bus_bits = tbits
      pcclk = int((2 * (1000 / ctime)) * tbits / 8); pcclk -= pcclk % 100
      pc = "PC5-" pcclk

      io = (int(b[6] / 32) % 8 == 0 ? 4 : (int(b[6] / 32) % 8 == 1 ? 8 : (int(b[6] / 32) % 8 == 2 ? 16 : 32)))
      dev_bits = io
      dens = 0
      if ((b[4] % 32) >= 1 && (b[4] % 32) <= 8) dens = pow2((b[4] % 32) + 1)
      die = 1
      i = int(b[4] / 32) % 8
      if (i == 1 || i == 2) die = 2; else if (i >= 3 && i <= 5) die = pow2(i + 1)
      ranks = int(b[234] / 8) % 8 + 1
      if (n >= 236 && dens > 0 && io > 0 && tbits >= io)
        size_mb = dens * 128 * die * (tbits / io) * ranks

      taa  = le16(b[30], b[31]) / 1000
      trcd = le16(b[32], b[33]) / 1000
      trp  = le16(b[34], b[35]) / 1000
      tras = le16(b[36], b[37]) / 1000
      cas = ceil(taa / ctime) "-" ceil(trcd / ctime) "-" ceil(trp / ctime) "-" ceil(tras / ctime)

      mask = b[24] + b[25] * 256 + b[26] * 65536 + b[27] * 16777216 + b[28] * 4294967296
      cas_list = casbits(mask, 20, 2, 39)

      voltage = ""
      if (n >= 554) {
        if (written(512, 513)) mfg = mfgname(b[512], b[513])
        part = ascii(521, 550)
        if (written(517, 520)) serial = hex4(517)
        date = mfgdate(515, 516)
      }
    }

    # ---- DDR2  (JESD21-C) ----------------------------------------------
    function decode_ddr2(   ctime, tbits, pcclk, ii, k) {
      spd_rev = sprintf("%d.%d", int(b[62] / 16), b[62] % 16)
      form = form_ddr2(b[20])
      ctime = int(b[9] / 16)
      if ((b[9] % 16) <= 9) ctime += (b[9] % 16) * 0.1
      else if ((b[9] % 16) == 10) ctime += 0.25
      else if ((b[9] % 16) == 11) ctime += 0.33
      else if ((b[9] % 16) == 12) ctime += 0.66
      else if ((b[9] % 16) == 13) ctime += 0.75
      if (ctime <= 0) return
      speed = int(2 * (1000 / ctime)); clock = int(speed / 2)
      tbits = b[7] * 256 + b[6]
      if (b[11] % 4) tbits -= 8
      bus_bits = tbits
      pcclk = int((2 * (1000 / ctime)) * tbits / 8); pcclk -= pcclk % 100
      pc = "PC2-" pcclk

      ii = (b[3] % 16) + (b[4] % 16) - 17
      k = ((b[5] % 8) + 1) * b[17]
      if (ii > 0 && ii <= 12 && k > 0) size_mb = pow2(ii) * k
      ranks = (b[5] % 8) + 1
      dev_bits = b[13]
      banks = b[17]; rows = b[3]; cols = b[4]

      if (written(64, 71)) mfg = mfgname_common(64)
      part = ascii(73, 90)
      if (written(95, 98)) serial = hex4(95)
      date = mfgdate(93, 94)
    }

    # ---- form-factor tables --------------------------------------------
    function form_ddr3(v) {
      if (v == 1) return "RDIMM"
      if (v == 2) return "UDIMM"
      if (v == 3) return "SO-DIMM"
      if (v == 4) return "Micro-DIMM"
      if (v == 5) return "Mini-RDIMM"
      if (v == 6) return "Mini-UDIMM"
      if (v == 7) return "Mini-CDIMM"
      if (v == 8) return "72b-SO-UDIMM"
      if (v == 9) return "72b-SO-RDIMM"
      if (v == 10) return "72b-SO-CDIMM"
      if (v == 11) return "LRDIMM"
      if (v == 12) return "16b-SO-DIMM"
      if (v == 13) return "32b-SO-DIMM"
      return ""
    }
    function form_ddr4(v) {
      v = v % 16
      if (v == 1) return "RDIMM"
      if (v == 2) return "UDIMM"
      if (v == 3) return "SO-DIMM"
      if (v == 4) return "LRDIMM"
      if (v == 5) return "Mini-RDIMM"
      if (v == 6) return "Mini-UDIMM"
      if (v == 8) return "72b-SO-RDIMM"
      if (v == 9) return "72b-SO-UDIMM"
      if (v == 12) return "16b-SO-DIMM"
      if (v == 13) return "32b-SO-DIMM"
      if (v == 15) return ""
      return sprintf("type 0x%02X", v)
    }
    function form_ddr5(v) {
      v = v % 16
      if (v == 1) return "RDIMM"
      if (v == 2) return "UDIMM"
      if (v == 3) return "SODIMM"
      if (v == 4) return "LRDIMM"
      if (v == 5) return "CUDIMM"
      if (v == 6) return "CSOUDIMM"
      if (v == 7) return "MRDIMM"
      if (v == 8) return "CAMM2"
      if (v == 10) return "DDIMM"
      if (v == 11) return "solder-down"
      return sprintf("type 0x%02X", v)
    }
    function form_ddr2(v,   t) {
      t = ""
      if (v % 2 == 1) t = "RDIMM"
      if (int(v / 2) % 2 == 1) t = t (t == "" ? "" : ", ") "UDIMM"
      if (int(v / 4) % 2 == 1) t = t (t == "" ? "" : ", ") "SO-DIMM"
      if (int(v / 8) % 2 == 1) t = t (t == "" ? "" : ", ") "Micro-DIMM"
      if (int(v / 16) % 2 == 1) t = t (t == "" ? "" : ", ") "Mini-RDIMM"
      if (int(v / 32) % 2 == 1) t = t (t == "" ? "" : ", ") "Mini-UDIMM"
      return t
    }

    # ---- main -----------------------------------------------------------
    { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }

    END {
      if (n < 64) { print "error=short"; exit 1 }
      load_vendors()

      tc = b[2]
      kind = ""
      if (tc == 4) kind = "SDR"
      else if (tc == 7) kind = "DDR"
      else if (tc == 8) kind = "DDR2"
      else if (tc == 11 || tc == 15) kind = "DDR3"
      else if (tc == 12 || tc == 14 || tc == 16 || tc == 17) kind = "DDR4"
      else if (tc == 18) kind = "DDR5"
      else if (tc == 19) kind = "LPDDR5"
      else { print "error=not-dram"; exit 1 }

      type = kind
      if (tc == 14) type = "DDR4E"
      if (tc == 15) type = "LPDDR3"
      if (tc == 16) type = "LPDDR4"
      if (tc == 17) type = "LPDDR4X"
      if (tc == 19) type = "LPDDR5"

      if (kind == "DDR3") decode_ddr3()
      else if (kind == "DDR4") decode_ddr4()
      else if (kind == "DDR5") decode_ddr5()
      else if (kind == "DDR2") decode_ddr2()
      else { print "type=" type; print "error=unsupported"; exit 2 }

      gsub(/[ \t]+$/, "", part)
      gsub(/[ \t]+$/, "", mfg)
      print "bus=" BUS
      print "addr=" ADDR
      print "type=" type
      if (form != "")       print "form=" form
      if (size_mb > 0 && size_mb < 4194304) print "size_mb=" size_mb
      if (speed > 0)        print "speed=" speed
      if (clock > 0)        print "clock=" clock
      if (pc != "")         print "pc=" pc
      if (cas != "" && cas != "--") print "cas=" cas
      if (cas_list != "")   print "cas_list=" cas_list
      if (ranks > 0)        print "ranks=" ranks
      if (bus_bits > 0)     print "bus_bits=" bus_bits
      if (dev_bits > 0)     print "dev_bits=" dev_bits
      if (voltage != "")    print "voltage=" voltage
      if (banks > 0)        print "banks=" banks
      if (rows > 0)         print "rows=" rows
      if (cols > 0)         print "cols=" cols
      if (mfg != "")        print "mfg=" mfg
      if (part != "")       print "part=" part
      if (serial != "")     print "serial=" serial
      if (date != "")       print "date=" date
      if (spd_rev != "" && spd_rev != "0.0" && spd_rev != "255.15") print "spd_rev=" spd_rev
      print "ok=1"
    }
  '
}
