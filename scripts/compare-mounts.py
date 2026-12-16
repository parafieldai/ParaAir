#!/usr/bin/env python3
"""Read benchmark for files on already mounted drives: ParaAir, or any other product's mount (rclone,
Google Drive, FlashDrive...) or a local path.

For each candidate file it times, per round: opening the file and its first range (time to first byte),
a distant range (a seek), optionally a whole sequential read, ffmpeg decoding one frame at a distant
timestamp, AVFoundation opening the file until it plays and seeking, a Quick Look thumbnail, and a pass
of scattered small reads. With --evict each round starts from an emptied ParaAir read cache (and Quick
Look thumbnail cache); --evict-command does the same for another product (its own way of dropping
downloaded data), so every round is a cold read. Bytes fetched per operation come from the ParaAir
object counters (--cli/--profile), a product's own counter (--counter-command) and the kernel's
per-flow network counters (--net-process, sampled from nettop), so small-read amplification can be compared
across products. Rounds report the median and the spread. Reads use F_NOCACHE so the macOS page cache
does not answer them; --os-cache turns that off.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import random
import re
import shutil
import statistics
import subprocess
import tempfile
import time


class OperationFailed(Exception):
    """An operation that ran but did not do its job (a nonzero exit, no thumbnail)."""


def measured(operation):
    """Times one operation. A failure is recorded (error and time to failure), not raised: a drive's
    error rate is part of the result, and summaries leave failed samples out."""
    start = time.perf_counter()
    try:
        result = operation()
    except OperationFailed as error:
        return {"milliseconds": None, "failedAfterMilliseconds": (time.perf_counter() - start) * 1000, "error": str(error)}
    except OSError as error:
        return {"milliseconds": None, "failedAfterMilliseconds": (time.perf_counter() - start) * 1000,
                "error": f"{error.__class__.__name__}: errno {error.errno}"}
    except subprocess.TimeoutExpired as error:
        return {"milliseconds": None, "failedAfterMilliseconds": (time.perf_counter() - start) * 1000,
                "error": f"timed out after {error.timeout:g} s"}
    return {"milliseconds": (time.perf_counter() - start) * 1000, "result": result}


def failures(value):
    """Failed operations anywhere in a round: every record carrying an error, including warm samples."""
    if isinstance(value, dict):
        return (1 if "error" in value else 0) + sum(failures(v) for v in value.values())
    if isinstance(value, list):
        return sum(failures(v) for v in value)
    return 0


class FlowCounter:
    """Bytes received by the product's network processes, from a background `nettop` sampling every flow once a
    second. nettop's per-process total covers only open connections (it drops when one closes), so each flow's
    last-seen total is kept after it closes and the sum only grows. Bytes a flow receives in its last second
    before closing can be missed. The process pattern matches nettop's "name.pid" row and may change between
    operations (a product that restarts its process on eviction)."""

    def __init__(self):
        import threading
        self.pattern, self.flows, self.lock = None, {}, threading.Lock()
        self.process = subprocess.Popen(["/usr/bin/nettop", "-L", "0", "-s", "1", "-x", "-J", "bytes_in", "-m", "tcp"],
                                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.samples = 0

    def read(self):
        owner = None
        for line in self.process.stdout:
            name, _, rest = line.rstrip("\n").partition(",")
            if name == "":
                self.samples += 1  # each sample starts with the ",bytes_in," header
                continue
            if name.startswith(("tcp4 ", "tcp6 ")):
                value = rest.split(",")[0]
                if owner and value.isdigit():
                    with self.lock:
                        key = (owner, name.split("<->")[0])
                        self.flows[key] = max(self.flows.get(key, 0), int(value))
            else:
                pattern = self.pattern
                owner = name if pattern and re.search(pattern, name) else None

    def total(self, pattern):
        """Bytes so far for processes matching pattern; waits for two fresh samples so recent bytes are in."""
        self.pattern = pattern
        target = self.samples + 2
        deadline = time.time() + 5
        while self.samples < target and time.time() < deadline:
            time.sleep(0.1)
        with self.lock:
            matched = sorted({o for o, _ in self.flows if re.search(pattern, o)})
            return {"bytes": sum(v for (o, _), v in self.flows.items() if re.search(pattern, o)), "processes": matched}

    def close(self):
        self.process.terminate()


def summary(values):
    values = [v for v in values if v is not None]
    if not values:
        return None
    return {"median": statistics.median(values), "min": min(values), "max": max(values), "n": len(values)}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--candidate", action="append", required=True, metavar="LABEL=FILE")
    parser.add_argument("--range-bytes", type=int, default=1024 * 1024, help="Size of the first and distant ranges")
    parser.add_argument("--seek-fraction", type=float, default=1.0,
                        help="Where the distant range ends, as a fraction of the file (1.0 = the last range)")
    parser.add_argument("--samples", type=int, default=5, help="Warm repeats of the first range per round")
    parser.add_argument("--rounds", type=int, default=1, help="Repeat the whole measurement; summaries give median and spread")
    parser.add_argument("--evict", action="store_true",
                        help="Before each round, evict the ParaAir read cache (needs --cli/--profile) and reset Quick Look's cache")
    parser.add_argument("--sequential", action="store_true", help="Read the whole file in order, cold then warm")
    parser.add_argument("--read-size", type=int, default=1024 * 1024, help="Read size for --sequential")
    parser.add_argument("--video-seek", type=float, metavar="SECONDS",
                        help="Time ffmpeg decoding one frame at this timestamp (needs ffmpeg)")
    parser.add_argument("--quick-look", action="store_true", help="Generate a native thumbnail for each supplied file")
    parser.add_argument("--play", action="store_true",
                        help="AVFoundation (QuickTime's framework) opens the file until it plays, then seeks to 50%% and 90%% "
                             "(scripts/avplay.swift, compiled into .runtime on first use)")
    parser.add_argument("--scattered", type=int, metavar="COUNT",
                        help="After a fresh eviction, COUNT reads of --scattered-bytes at random aligned offsets")
    parser.add_argument("--scattered-bytes", type=int, default=32 * 1024)
    parser.add_argument("--seed", type=int, default=20261216, help="Random offsets for --scattered (same in every run)")
    parser.add_argument("--evict-command", metavar="SHELL",
                        help="Another product's way of dropping downloaded data, run (untimed) wherever --evict evicts ParaAir")
    parser.add_argument("--counter-command", metavar="SHELL",
                        help="Prints a JSON object of the product's own numeric counters; deltas are recorded per operation")
    parser.add_argument("--net-pids-command", metavar="SHELL",
                        help="Prints the PIDs of the product's network processes (for a product that restarts them on "
                             "eviction); counted like --net-process")
    parser.add_argument("--net-process", metavar="REGEX",
                        help="Count bytes received by processes whose nettop row (name.pid) matches (the product's network process)")
    parser.add_argument("--os-cache", action="store_true", help="Allow the macOS page cache to answer reads")
    parser.add_argument("--settle", type=float, default=0.0, help="Seconds to wait after evicting, before a round")
    parser.add_argument("--cli", type=Path, help="Optional ParaAir CLI for persistent object-byte counters")
    parser.add_argument("--profile")
    parser.add_argument("--state-dir", type=Path)
    args = parser.parse_args()
    if not 1 <= args.range_bytes <= 64 * 1024 * 1024 or not 1 <= args.samples <= 100:
        parser.error("Range must be 1..64MiB and samples 1..100")
    if not 1 <= args.rounds <= 20 or not 0 < args.seek_fraction <= 1:
        parser.error("Rounds must be 1..20 and --seek-fraction in (0, 1]")
    if not 4096 <= args.read_size <= 64 * 1024 * 1024:
        parser.error("--read-size must be 4KiB..64MiB")
    if bool(args.cli) != bool(args.profile):
        parser.error("--cli and --profile must be supplied together")
    if args.evict and not (args.cli or args.evict_command):
        parser.error("--evict needs --cli and --profile, or --evict-command")
    if args.scattered is not None and not (1 <= args.scattered <= 10000 and 512 <= args.scattered_bytes <= 16 * 1024 * 1024):
        parser.error("--scattered must be 1..10000 reads of 512B..16MiB")
    ffmpeg = shutil.which("ffmpeg") if args.video_seek is not None else None
    if args.video_seek is not None and not ffmpeg:
        parser.error("--video-seek needs ffmpeg on PATH")

    def paraair(*command):
        cmd = [str(args.cli.resolve())]
        if args.state_dir:
            cmd += ["--state-dir", str(args.state_dir.resolve())]
        cmd += list(command)
        return json.loads(subprocess.run(cmd, check=True, capture_output=True, text=True, timeout=120).stdout)

    def status():
        if not args.cli:
            return None
        drive = paraair("status", args.profile, "--json")["drive"]
        return {"objectGetRequests": drive["objectGetRequests"], "objectReadBytes": drive["objectReadBytes"],
                "cacheBytes": drive["cacheBytes"]}

    def delta(before, after):
        if before is None or after is None:
            return None
        return {"objectGetRequests": after["objectGetRequests"] - before["objectGetRequests"],
                "objectReadBytes": after["objectReadBytes"] - before["objectReadBytes"]}

    def product_counters():
        if not args.counter_command:
            return None
        process = subprocess.run(args.counter_command, shell=True, capture_output=True, text=True, timeout=120)
        try:
            return {k: v for k, v in json.loads(process.stdout).items() if isinstance(v, (int, float))}
        except ValueError:
            return None

    def snapshot():
        pattern = args.net_process
        if args.net_pids_command:
            pids = subprocess.run(args.net_pids_command, shell=True, capture_output=True, text=True, timeout=60).stdout.split()
            pattern = r"\.(" + "|".join(p for p in pids if p.isdigit()) + r")$" if pids else None
        return {"paraair": status(), "product": product_counters(),
                "network": flows.total(pattern) if pattern else None}

    def counted(operation):
        before = snapshot()
        record = measured(operation)
        after = snapshot()
        record["fetched"] = delta(before["paraair"], after["paraair"])
        if before["product"] is not None and after["product"] is not None:
            record["productCounters"] = {k: after["product"][k] - v for k, v in before["product"].items() if k in after["product"]}
        if before["network"] is not None and after["network"] is not None:
            record["networkBytesIn"] = after["network"]["bytes"] - before["network"]["bytes"]
            record["networkProcesses"] = after["network"]["processes"]
        return record

    def evict():
        """Untimed: empty the ParaAir read cache and/or run the other product's eviction, then settle."""
        result = {}
        if args.cli:
            result["paraairEvictedBytes"] = paraair("cache", args.profile, "--evict", "--json").get("evictedBytes")
        if args.evict_command:
            process = subprocess.run(args.evict_command, shell=True, capture_output=True, text=True, timeout=900)
            if process.returncode != 0:
                raise SystemExit(f"--evict-command failed ({process.returncode}): {process.stderr.strip()[-400:]}")
            result["evictCommand"] = process.stdout.strip()[-400:]
        if args.settle:
            time.sleep(args.settle)
        return result

    flows = FlowCounter() if (args.net_process or args.net_pids_command) else None
    avplay = None
    if args.play:
        avplay = Path(__file__).resolve().parent.parent / ".runtime" / "avplay"
        source = Path(__file__).resolve().parent / "avplay.swift"
        if not avplay.exists() or avplay.stat().st_mtime < source.stat().st_mtime:
            avplay.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["/usr/bin/swiftc", "-O", "-o", str(avplay), str(source)], check=True)

    def open_file(file):
        fd = os.open(file, os.O_RDONLY)
        if not args.os_cache:
            fcntl.fcntl(fd, fcntl.F_NOCACHE, 1)
        return fd

    def sequential(file, size):
        fd = open_file(file)
        try:
            total, offset = 0, 0
            while offset < size:
                chunk = os.pread(fd, args.read_size, offset)
                if not chunk:
                    break
                total += len(chunk); offset += len(chunk)
            return total
        finally:
            os.close(fd)

    report = {"limitations": "Supplied, already mounted paths only; nothing is mounted or installed. With --evict, the "
                             "ParaAir read cache (or, with --evict-command, the other product's) is emptied before each round; "
                             "provider-side caches are not controlled. networkBytesIn counts all traffic of the matched "
                             "processes, so other activity of the same app adds to it. "
                             "File metadata may still be cached by the drive. Without --evict, the first round is only "
                             "the first in this run, not proven cold.",
              "settings": {k: (str(v) if isinstance(v, Path) else v) for k, v in vars(args).items()},
              "candidates": []}
    scratch = Path(__file__).resolve().parent.parent / ".runtime"
    scratch.mkdir(parents=True, exist_ok=True)
    for candidate in args.candidate:
        label, separator, value = candidate.partition("=")
        if not separator or not label:
            parser.error("--candidate must be LABEL=FILE")
        file = Path(value).resolve(strict=True)
        if not file.is_file():
            parser.error("Each candidate must be a regular file")
        size = file.stat().st_size
        seek_offset = max(0, min(size - args.range_bytes, int(size * args.seek_fraction) - args.range_bytes))
        rounds = []
        for number in range(args.rounds):
            entry = {"round": number + 1}
            if args.evict:
                entry["evicted"] = evict()
                if args.quick_look:
                    subprocess.run(["/usr/bin/qlmanage", "-r", "cache"], capture_output=True, timeout=60)
            entry["listing"] = measured(lambda: len(os.listdir(file.parent)))

            def first_byte():
                start = time.perf_counter()
                fd = open_file(file)
                opened = time.perf_counter()
                try:
                    length = len(os.pread(fd, args.range_bytes, 0))
                finally:
                    os.close(fd)
                return {"openMilliseconds": (opened - start) * 1000, "bytes": length}
            entry["openAndFirstRange"] = counted(first_byte)

            def distant():
                fd = open_file(file)
                try:
                    return len(os.pread(fd, args.range_bytes, seek_offset))
                finally:
                    os.close(fd)
            entry["distantRange"] = counted(distant)
            opened = measured(lambda: open_file(file))
            if "error" in opened:
                entry["warmFirstRange"] = {"open": opened, "samples": []}
            else:
                fd = opened.pop("result")
                try:
                    entry["warmFirstRange"] = {"open": opened, "samples": [measured(lambda: len(os.pread(fd, args.range_bytes, 0)))
                                                                         for _ in range(args.samples)]}
                finally:
                    os.close(fd)
            if args.video_seek is not None:
                if args.evict:
                    entry["evictedBeforeVideoSeek"] = evict()  # untimed; the distant range may sit near the frame

                def frame():
                    process = subprocess.run([ffmpeg, "-v", "error", "-ss", str(args.video_seek), "-i", str(file),
                                              "-frames:v", "1", "-f", "null", "-"], capture_output=True, text=True, timeout=300)
                    if process.returncode != 0:
                        last = (process.stderr.strip().splitlines() or [""])[-1][:200]
                        raise OperationFailed(f"ffmpeg exited {process.returncode}: {last}")
                    return process.returncode
                entry["videoSeekFrame"] = counted(frame)
            if args.play:
                if args.evict:
                    entry["evictedBeforePlay"] = evict()  # untimed; the ffmpeg seek above read the index and a keyframe

                def play():
                    process = subprocess.run([str(avplay), str(file), "0.5", "0.9"], capture_output=True, text=True, timeout=600)
                    try:
                        result = json.loads(process.stdout)
                    except ValueError:
                        raise OperationFailed(f"avplay exited {process.returncode}: {process.stderr.strip()[-200:]}")
                    if result.get("start_first_frame_s") is None:
                        raise OperationFailed(f"never played: {json.dumps(result)[:200]}")
                    return result
                entry["play"] = counted(play)
            if args.quick_look:
                if args.evict:
                    entry["evictedBeforeQuickLook"] = evict()  # untimed; the reads above cached part of the file
                    subprocess.run(["/usr/bin/qlmanage", "-r", "cache"], capture_output=True, timeout=60)
                with tempfile.TemporaryDirectory(prefix="quicklook-", dir=scratch) as directory:
                    def thumbnail():
                        process = subprocess.run(["/usr/bin/qlmanage", "-t", "-s", "256", "-o", directory, str(file)],
                                                 capture_output=True, text=True, timeout=120)
                        thumbnails = len(list(Path(directory).iterdir()))
                        if process.returncode != 0 or thumbnails == 0:
                            raise OperationFailed(f"qlmanage exited {process.returncode} with {thumbnails} thumbnails")
                        return {"exitCode": process.returncode, "thumbnails": thumbnails}
                    entry["quickLook"] = counted(thumbnail)
            if args.scattered:
                if args.evict:
                    entry["evictedBeforeScattered"] = evict()
                block = args.scattered_bytes
                offsets = random.Random(args.seed).sample(range(max(1, size // block)), min(args.scattered, max(1, size // block)))

                def scattered():
                    fd = open_file(file)
                    times = []
                    try:
                        for index in offsets:
                            start = time.perf_counter()
                            os.pread(fd, block, index * block)
                            times.append((time.perf_counter() - start) * 1000)
                    finally:
                        os.close(fd)
                    return {"reads": len(times), "requestedBytes": len(times) * block,
                            "perReadMilliseconds": summary(times)}
                record = counted(scattered)
                if record.get("result"):
                    requested = record["result"]["requestedBytes"]
                    downloaded = {"paraairObjectBytes": (record.get("fetched") or {}).get("objectReadBytes"),
                                  "networkBytesIn": record.get("networkBytesIn")}
                    downloaded.update({f"product:{k}": v for k, v in (record.get("productCounters") or {}).items()})
                    record["amplification"] = {k: v / requested for k, v in downloaded.items() if v is not None}
                entry["scattered"] = record
            if args.sequential:
                if args.evict:
                    # The range reads, thumbnails and seeks above may have cached part or all of the file; untimed.
                    entry["evictedBeforeSequential"] = evict()
                cold = counted(lambda: sequential(file, size))
                warm = counted(lambda: sequential(file, size))
                for record in (cold, warm):
                    seconds = (record["milliseconds"] or 0) / 1000
                    record["mebibytesPerSecond"] = record["result"] / (1 << 20) / seconds if seconds > 0 else None
                entry["sequentialCold"] = cold
                entry["sequentialWarm"] = warm
            rounds.append(entry)

        def values(key, field="milliseconds"):
            return [r[key][field] for r in rounds if key in r and r[key].get(field) is not None]
        record = {"label": label, "file": str(file), "logicalBytes": size, "distantOffset": seek_offset, "rounds": rounds,
                  "summary": {
                      "listingMilliseconds": summary(values("listing")),
                      "openAndFirstRangeMilliseconds": summary(values("openAndFirstRange")),
                      "distantRangeMilliseconds": summary(values("distantRange")),
                      "warmFirstRangeMilliseconds": summary([statistics.median(w) for w in
                                                             ([v["milliseconds"] for v in r["warmFirstRange"]["samples"]
                                                               if v["milliseconds"] is not None] for r in rounds) if w]),
                      "videoSeekFrameMilliseconds": summary(values("videoSeekFrame")),
                      "quickLookMilliseconds": summary(values("quickLook")),
                      "playOpenToPlayingSeconds": summary([r["play"]["result"].get("open_to_playing_s") for r in rounds
                                                           if r.get("play", {}).get("result")]),
                      "playSeekToFrameSeconds": summary([s.get("first_frame_after_seek_s") for r in rounds
                                                         if r.get("play", {}).get("result") for s in r["play"]["result"]["seeks"]]),
                      "playStalls": summary([r["play"]["result"].get("stalls") for r in rounds if r.get("play", {}).get("result")]),
                      "scatteredMilliseconds": summary(values("scattered")),
                      "scatteredPerReadMedianMilliseconds": summary([r["scattered"]["result"]["perReadMilliseconds"]["median"]
                                                                     for r in rounds if r.get("scattered", {}).get("result")]),
                      "scatteredNetworkAmplification": summary([r["scattered"].get("amplification", {}).get("networkBytesIn")
                                                                for r in rounds if "scattered" in r]),
                      "scatteredParaAirAmplification": summary([r["scattered"].get("amplification", {}).get("paraairObjectBytes")
                                                                for r in rounds if "scattered" in r]),
                      "sequentialColdMiBPerSecond": summary(values("sequentialCold", "mebibytesPerSecond")),
                      "sequentialWarmMiBPerSecond": summary(values("sequentialWarm", "mebibytesPerSecond")),
                  },
                  "failedOperations": sum(failures(r) for r in rounds)}
        report["candidates"].append(record)
    if flows:
        flows.close()
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
