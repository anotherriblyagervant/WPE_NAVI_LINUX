#!/usr/bin/env bash
# Emit one JSON object (single line) for Copland LOG sysinfo.
# Reads /proc only (no journal). Optional fullscreen early-exit (X11/XWayland).
# Usage: sysinfo-snapshot.sh [--force]
#   --force  skip fullscreen pause check (always collect)
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force|force=1) FORCE=1 ;;
  esac
done

emit_paused() {
  printf '%s\n' '{"paused":true}'
}

# Cheap X11/XWayland probe: active window only (not every client).
# Native Wayland-only fullscreen fails open here; QML also pauses on Frozen.
x11_active_fullscreen() {
  command -v xprop >/dev/null 2>&1 || return 1
  [[ -n "${DISPLAY:-}" ]] || return 1
  local root wid st
  root="$(xprop -root _NET_ACTIVE_WINDOW 2>/dev/null || true)"
  # Example: _NET_ACTIVE_WINDOW(WINDOW): window id # 0x200000
  wid="${root##*# }"
  wid="${wid%%[[:space:]]*}"
  [[ "$wid" == 0x* ]] || return 1
  [[ "$wid" != "0x0" && "$wid" != "0x00" ]] || return 1
  st="$(xprop -id "$wid" _NET_WM_STATE 2>/dev/null || true)"
  [[ "$st" == *"_NET_WM_STATE_FULLSCREEN"* ]]
}

if [[ "$FORCE" != "1" ]] && x11_active_fullscreen; then
  emit_paused
  exit 0
fi

# Prefer python3 for one-shot /proc parse (same dependency pattern as mpris-snapshot).
if command -v python3 >/dev/null 2>&1; then
  # stderr reaches plasmashell journal (helps diagnose collector failures).
  python3 - <<'PY' && exit 0
import heapq
import json
import os
import time

try:
    PAGE_SIZE = int(os.sysconf("SC_PAGE_SIZE"))
except Exception:
    PAGE_SIZE = 4096
try:
    CLK_TCK = float(os.sysconf("SC_CLK_TCK"))
except Exception:
    CLK_TCK = 100.0

CPU_STATE = "/dev/shm/copland-sysinfo-cpu.prev"
PROC_STATE = "/dev/shm/copland-sysinfo-procs.prev"


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def meminfo():
    total = avail = swap_t = swap_f = 0
    for line in read_text("/proc/meminfo").splitlines():
        if line.startswith("MemTotal:"):
            total = int(line.split()[1])
        elif line.startswith("MemAvailable:"):
            avail = int(line.split()[1])
        elif line.startswith("SwapTotal:"):
            swap_t = int(line.split()[1])
        elif line.startswith("SwapFree:"):
            swap_f = int(line.split()[1])
    used = max(0, total - avail)
    swap_used = max(0, swap_t - swap_f)

    def gib(kib):
        return round(kib / (1024.0 * 1024.0), 1)

    return gib(used), gib(total), gib(swap_used), gib(swap_t)


def load1():
    parts = read_text("/proc/loadavg").split()
    try:
        return float(parts[0]) if parts else 0.0
    except ValueError:
        return 0.0


def cpu_times():
    for line in read_text("/proc/stat").splitlines():
        if line.startswith("cpu "):
            cols = line.split()[1:]
            vals = [int(x) for x in cols]
            idle = vals[3] + (vals[4] if len(vals) > 4 else 0)
            return sum(vals), idle
    return 0, 0


def cpu_pct():
    # System CPU% from jiffy deltas between polls.
    t1, i1 = cpu_times()
    prev_t = prev_i = None
    try:
        raw = open(CPU_STATE, "r", encoding="utf-8").read().strip().split()
        if len(raw) >= 2:
            prev_t, prev_i = int(raw[0]), int(raw[1])
    except Exception:
        pass
    try:
        with open(CPU_STATE, "w", encoding="utf-8") as f:
            f.write("%d %d\n" % (t1, i1))
    except Exception:
        pass
    if prev_t is None or t1 <= prev_t:
        return 0.0
    dt = t1 - prev_t
    di = i1 - prev_i
    if dt <= 0:
        return 0.0
    busy = max(0.0, 1.0 - (di / float(dt)))
    return round(busy * 100.0, 1)


def proc_name(pid):
    comm = read_text("/proc/%d/comm" % pid).strip()
    if comm:
        return comm[:24]
    cmd = read_text("/proc/%d/cmdline" % pid).replace("\x00", " ").strip()
    if not cmd:
        return "?"
    base = os.path.basename(cmd.split()[0])
    return (base or "?")[:24]


def proc_stats(pid):
    # /proc/pid/stat: utime(14) stime(15) rss(24) after comm — 0-based in rest[].
    raw = read_text("/proc/%d/stat" % pid)
    if not raw:
        return None
    try:
        rparen = raw.rfind(")")
        rest = raw[rparen + 2 :].split()
        utime = int(rest[11])
        stime = int(rest[12])
        rss = int(rest[21])  # pages
    except Exception:
        return None
    rss_mb = round((rss * PAGE_SIZE) / (1024.0 * 1024.0), 1)
    return utime + stime, rss_mb


def top_procs(n, now):
    # Scan all PIDs so newly busy processes can enter the top list.
    # Persist ticks for every scanned pid (not top-N only) so the next sample
    # has a real delta for newcomers after one interval.
    prev = {}
    prev_ts = None
    try:
        with open(PROC_STATE, "r", encoding="utf-8") as f:
            first = True
            for line in f:
                parts = line.split()
                if first and len(parts) == 1 and parts[0].startswith("t="):
                    try:
                        prev_ts = float(parts[0][2:])
                    except ValueError:
                        pass
                    first = False
                    continue
                first = False
                if len(parts) >= 2:
                    prev[int(parts[0])] = int(parts[1])
    except Exception:
        pass

    samples = []
    cur = {}
    try:
        pids = [int(p) for p in os.listdir("/proc") if p.isdigit()]
    except OSError:
        pids = []

    for pid in pids:
        st = proc_stats(pid)
        if st is None:
            continue
        ticks, rss_mb = st
        cur[pid] = ticks
        if pid in prev:
            delta = ticks - prev[pid]
            if delta < 0:
                delta = 0
        else:
            # First sighting: no prior sample → 0 CPU this tick; still ranked by RSS.
            delta = 0
        samples.append((delta, rss_mb, pid))

    try:
        with open(PROC_STATE, "w", encoding="utf-8") as f:
            f.write("t=%.3f\n" % now)
            for pid, ticks in cur.items():
                f.write("%d %d\n" % (pid, ticks))
    except Exception:
        pass

    if prev_ts is not None:
        interval = now - prev_ts
        if interval < 0.2:
            interval = 0.2
        elif interval > 10.0:
            interval = 10.0
    else:
        interval = 1.5

    top = heapq.nlargest(n, samples, key=lambda x: (x[0], x[1]))
    out = []
    for delta, rss_mb, pid in top:
        cpu = round((delta / CLK_TCK) / interval * 100.0, 1) if CLK_TCK > 0 else 0.0
        if cpu > 999.9:
            cpu = 999.9
        out.append({
            "pid": pid,
            "name": proc_name(pid),
            "cpu": cpu,
            "rssMb": rss_mb,
        })
    return out


now = time.time()
mem_u, mem_t, swap_u, swap_t = meminfo()
payload = {
    "paused": False,
    "memUsedG": mem_u,
    "memTotalG": mem_t,
    "swapUsedG": swap_u,
    "swapTotalG": swap_t,
    "load1": round(load1(), 2),
    "cpuPct": cpu_pct(),
    # 4 sysinfo rows (MEM/SWAP/LOAD/CPU) + 17 procs ≈ 21 LOG lines (fills the panel).
    "procs": top_procs(17, now),
    "ts": int(now),
}
print(json.dumps(payload, separators=(",", ":"), ensure_ascii=False))
PY
fi

# Minimal bash fallback if python3 missing — one meminfo pass + loadavg.
ts="$(date +%s 2>/dev/null || echo 0)"
load1="$(awk '{print $1; exit}' /proc/loadavg 2>/dev/null || echo 0)"
awk -v ts="$ts" -v l="$load1" '
  /^MemTotal:/ { mt=$2 }
  /^MemAvailable:/ { ma=$2 }
  /^SwapTotal:/ { st=$2 }
  /^SwapFree:/ { sf=$2 }
  END {
    if (mt == "") mt=0
    if (ma == "") ma=0
    if (st == "") st=0
    if (sf == "") sf=0
    mu = (mt - ma) / 1048576.0
    mtg = mt / 1048576.0
    su = (st - sf) / 1048576.0
    stg = st / 1048576.0
    printf "{\"paused\":false,\"memUsedG\":%.1f,\"memTotalG\":%.1f,\"swapUsedG\":%.1f,\"swapTotalG\":%.1f,\"load1\":%s,\"cpuPct\":0,\"procs\":[],\"ts\":%s}\n", mu, mtg, su, stg, l, ts
  }
' /proc/meminfo
