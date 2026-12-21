#!/usr/bin/env python3
"""Fetch 5 years of daily EOD bars for every PSX equity into a staging directory.

Deliberately slow. dps.psx.com.pk is a live exchange server and 750+ rapid
requests from one address looks like abuse; being throttled would cost us the
data source, which is far worse than waiting ten minutes.

Resumable: one CSV per symbol. A symbol with a non-empty file is skipped, so an
interrupted or throttled run loses nothing and re-running continues where it
stopped.

Usage:  python3 fetch_eod.py [--workers 3] [--limit N] [--out DIR]
"""
import argparse
import csv
import datetime as dt
import json
import os
import random
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

SYMBOLS_URL = "https://dps.psx.com.pk/symbols"
EOD_URL = "https://dps.psx.com.pk/timeseries/eod/{}"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/120.0 Safari/537.36")
PKT = dt.timezone(dt.timedelta(hours=5))   # Asia/Karachi, no DST

_print_lock = threading.Lock()
_pace_lock = threading.Lock()
_last_request = [0.0]


def log(msg):
    with _print_lock:
        print(msg, flush=True)


def get(url, timeout=30, tries=4, min_gap=0.30):
    """GET with global pacing and exponential backoff."""
    last = None
    for attempt in range(tries):
        # Global pacing: no two requests closer than min_gap, whatever the worker count.
        with _pace_lock:
            wait = min_gap - (time.monotonic() - _last_request[0])
            if wait > 0:
                time.sleep(wait)
            _last_request[0] = time.monotonic()
        req = urllib.request.Request(url, headers={"User-Agent": UA,
                                                   "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read().decode("utf-8"))
        except (urllib.error.URLError, urllib.error.HTTPError,
                json.JSONDecodeError, TimeoutError, OSError) as e:
            last = e
            backoff = (2 ** attempt) + random.uniform(0, 0.5)
            if attempt < tries - 1:
                time.sleep(backoff)
    raise RuntimeError(f"failed after {tries} tries: {url} ({last})")


def session_date(ts):
    """EOD timestamps land at ~16:00 PKT; take the Karachi calendar date."""
    return dt.datetime.fromtimestamp(ts, PKT).date().isoformat()


def fetch_symbol(sym, outdir):
    path = os.path.join(outdir, f"{sym}.csv")
    if os.path.exists(path) and os.path.getsize(path) > 0:
        return sym, "skip", 0
    payload = get(EOD_URL.format(urllib.parse.quote(sym)))
    if payload.get("status") != 1:
        return sym, f"status={payload.get('status')}", 0
    rows = payload.get("data") or []
    tmp = path + ".part"
    n = 0
    with open(tmp, "w", newline="") as fh:
        w = csv.writer(fh)
        for r in rows:
            if len(r) < 3:
                continue
            ts, close, volume = r[0], r[1], r[2]
            openp = r[3] if len(r) > 3 else ""
            if close is None:
                continue
            w.writerow([sym, session_date(ts), openp, close, int(volume or 0)])
            n += 1
    os.replace(tmp, path)          # atomic: a partial file never looks complete
    return sym, "ok", n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--workers", type=int, default=3)
    ap.add_argument("--limit", type=int, default=0, help="fetch only the first N (testing)")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                  "staging", "eod"))
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    log(f"symbol list -> {SYMBOLS_URL}")
    syms = get(SYMBOLS_URL)
    equities = sorted(s["symbol"].strip() for s in syms
                      if not s.get("isDebt") and not s.get("isETF"))
    if args.limit:
        equities = equities[:args.limit]
    log(f"{len(equities)} equities to fetch, {args.workers} workers, staging -> {args.out}")

    done = ok = skipped = failed = total_rows = 0
    t0 = time.monotonic()
    problems = []

    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = {pool.submit(fetch_symbol, s, args.out): s for s in equities}
        for fut in as_completed(futures):
            sym = futures[fut]
            try:
                sym, status, n = fut.result()
                if status == "ok":
                    ok += 1
                    total_rows += n
                elif status == "skip":
                    skipped += 1
                else:
                    failed += 1
                    problems.append((sym, status))
            except Exception as e:                      # noqa: BLE001
                failed += 1
                problems.append((sym, str(e)[:80]))
            done += 1
            if done % 50 == 0 or done == len(equities):
                el = time.monotonic() - t0
                rate = done / el if el else 0
                eta = (len(equities) - done) / rate if rate else 0
                log(f"  {done}/{len(equities)}  ok={ok} skip={skipped} fail={failed} "
                    f"rows={total_rows}  {el:.0f}s elapsed, ~{eta:.0f}s left")

    log(f"\ndone in {time.monotonic() - t0:.0f}s — ok={ok} skipped={skipped} "
        f"failed={failed} rows={total_rows}")
    if problems:
        log(f"{len(problems)} problem symbols (first 15):")
        for s, why in problems[:15]:
            log(f"   {s}: {why}")
        with open(os.path.join(args.out, "_problems.txt"), "w") as fh:
            for s, why in problems:
                fh.write(f"{s}\t{why}\n")


if __name__ == "__main__":
    sys.exit(main())
