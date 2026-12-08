#!/usr/bin/env python3
"""Host-side live UDP diagnostic receiver & stall watchdog for BananaOS Balatro.

Receives compact JSON-line telemetry packets streamed from compat/banana/diag.lua
over UDP (BANANA_DIAG_HOST=<host-ip>:<port>). Because packets arrive off-device
in real time, the last heartbeat before a hard freeze is preserved even if the
handheld freezes before exFAT writeback completes.

Usage:
  python3 tools/live-diag-host.py --port 55110 --out out/session.jsonl --stall-sec 3.0
"""

import argparse
import json
import os
import socket
import sys
import time


def main() -> int:
    ap = argparse.ArgumentParser(description="Live UDP diagnostic receiver & stall watchdog")
    ap.add_argument("--bind", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    ap.add_argument("--port", type=int, default=55110, help="UDP listen port (default: 55110)")
    ap.add_argument("--out", default="out/live-diag.jsonl", help="Output JSONL log path")
    ap.add_argument("--stall-sec", type=float, default=3.0, help="Seconds without heartbeat to flag stall")
    ap.add_argument("--duration", type=float, default=0.0, help="Auto-exit after N seconds (0 = until Ctrl-C)")
    args = ap.parse_args()

    out_dir = os.path.dirname(os.path.abspath(args.out))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.bind, args.port))
    sock.settimeout(0.5)

    start = time.monotonic()
    last_rx = None
    last_sample = None
    stall_reported = False
    packets = 0

    print(f"[host-diag] Listening on udp://{args.bind}:{args.port} -> {args.out}", flush=True)

    with open(args.out, "a", encoding="utf-8") as logf:
        try:
            while True:
                now = time.monotonic()
                if args.duration > 0 and (now - start) >= args.duration:
                    break
                try:
                    data, addr = sock.recvfrom(65535)
                except socket.timeout:
                    if last_rx is not None and not stall_reported and (now - last_rx) >= args.stall_sec:
                        stall_reported = True
                        alert = {
                            "type": "host_stall_alert",
                            "host_ts": round(time.time(), 3),
                            "silent_sec": round(now - last_rx, 2),
                            "last_sample": last_sample,
                        }
                        logf.write(json.dumps(alert) + "\n")
                        logf.flush()
                        print(f"[host-diag] WARNING: heartbeat stall > {args.stall_sec:.1f}s! last={last_sample}", flush=True)
                    continue

                last_rx = time.monotonic()
                stall_reported = False
                for raw in data.decode("utf-8", errors="replace").splitlines():
                    raw = raw.strip()
                    if not raw:
                        continue
                    packets += 1
                    try:
                        obj = json.loads(raw)
                    except json.JSONDecodeError:
                        obj = {"type": "raw", "line": raw}
                    obj["host_ts"] = round(time.time(), 3)
                    obj["src"] = f"{addr[0]}:{addr[1]}"
                    logf.write(json.dumps(obj) + "\n")
                    logf.flush()
                    if obj.get("type") == "sample":
                        last_sample = obj
                        print(
                            f"[seq={obj.get('seq')} t={obj.get('uptime')}s] "
                            f"fps={obj.get('fps')} rss={obj.get('rss_kb',0)//1024}MB "
                            f"avail={obj.get('mem_avail_kb',0)//1024}MB shmem={obj.get('shmem_kb',0)//1024}MB "
                            f"tex={obj.get('tex_kb',0)//1024}MB rumble={obj.get('rumble_mode')}({obj.get('rumble_sent')}/{obj.get('rumble_suppressed')}) "
                            f"state={obj.get('state')} ante={obj.get('ante')}",
                            flush=True,
                        )
                    else:
                        print(f"[event] {obj.get('kind', obj.get('type'))}: {obj.get('msg', obj)}", flush=True)
        except KeyboardInterrupt:
            pass
        finally:
            sock.close()

    print(f"[host-diag] Done. Received {packets} packets.", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
