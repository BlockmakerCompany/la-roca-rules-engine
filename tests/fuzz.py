#!/usr/bin/env python3
# =============================================================================
# tests/fuzz.py - Continuous fuzzing harness for La Roca Rules Engine.
#
# Attacks the HTTP parser, the SHM frame reader, the context mapper and the
# lexer with truncated frames, oversized payloads, null-byte injections,
# pathological parentheses and random mutations.
#
# The engine must survive every input: no SIGSEGV, no hang, no unbounded RSS
# growth. Exit code 0 means the property held for the whole campaign.
# =============================================================================

import argparse
import os
import random
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

HOST = "127.0.0.1"


def seed_corpus():
    """Structured but hostile inputs, all expected to be survivable."""
    rule = b"MODE=AND\nx=8,y=2,z=5,role=\"admin\"\nx>y\nz<x\ny=2\n(role = \"admin\" AND #role > 3)"
    seeds = [
        b"",
        b"\x00" * 16,
        b"GET",
        b"GET /",
        b"GET /live",
        b"GET /live HTTP/1.1\r\n",
        b"GET /live HTTP/1.1\r\n\r\n",
        b"POST /eval HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n" + b"A" * 64,
        b"POST /eval HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
        b"POST /eval HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        b"POST /eval HTTP/1.1\r\nContent-Length: 5\r\n\r\nabc",
        b"POST /eval HTTP/1.1\r\nContent-Length: 3\r\nContent-Length: 9\r\n\r\nabc",
        b"GET " + b"/" * 5000 + b" HTTP/1.1\r\n\r\n",
        b"GET /live HTTP/1.1\r\n" + b"X: y\r\n" * 2000 + b"\r\n",
        b"POST /eval HTTP/1.1\r\nContent-Length: 60\r\n\r\n" + b"(" * 60,
        b"POST /eval HTTP/1.1\r\nContent-Length: 60\r\n\r\n" + b")" * 60,
        b"POST /eval HTTP/1.1\r\nContent-Length: 60\r\n\r\n" + b"((((a=1))))",
        b"POST /eval HTTP/1.1\r\nContent-Length: 30\r\n\r\nMODE=OR\n\n1>9\n2=3\n4<0",
        b"POST /eval HTTP/1.1\r\nContent-Length: %d\r\n\r\n" % len(rule) + rule,
        b"POST /v1/eval HTTP/1.1\r\nContent-Length: 7\r\n\r\n7>2\n\n\n",
        b"POST /eval HTTP/1.1\r\nContent-Length: 9\r\n\r\nkey=\xff\xfe\x00\x01",
        b"POST /eval HTTP/1.1\r\nContent-Length: 12\r\n\r\na=1,b=2\na>1",
        b"POST /eval HTTP/1.1\r\nContent-Length: 20\r\n\r\nrole=\"admin\nrole=admin",
        b"POST /eval HTTP/1.1\r\nContent-Length: 22\r\n\r\nx=\"\x00\x00\x00\"\nx=\"\"",
        b"GET /metrics HTTP/1.1\r\n\r\n",
        b"GET /ready HTTP/1.1\r\n\r\n",
        b"\r\n\r\n",
        b"HTTP/1.1\r\n\r\n",
    ]
    return seeds


def mutate(rng, data, max_len=9000):
    b = bytearray(data)
    for _ in range(rng.randint(1, 8)):
        op = rng.randint(0, 5)
        if op == 0 and b:                       # flip a byte
            i = rng.randrange(len(b))
            b[i] ^= 1 << rng.randrange(8)
        elif op == 1 and b:                     # delete a slice
            i = rng.randrange(len(b))
            del b[i:i + rng.randint(1, 16)]
        elif op == 2:                          # insert junk
            i = rng.randrange(len(b) + 1)
            junk = bytes(rng.randrange(256) for _ in range(rng.randint(1, 32)))
            b[i:i] = junk
        elif op == 3 and b:                     # duplicate a slice
            i = rng.randrange(len(b))
            j = min(len(b), i + rng.randint(1, 64))
            b[i:i] = b[i:j]
        elif op == 4:                          # inject a pathological token
            tok = rng.choice([b"(", b")", b"=", b"\x00", b"\r\n\r\n", b"\xff",
                              b"shm_str(0)", b"shm_f64(64, 9)", b"@shm:0",
                              b"NOW", b"AND", b"OR", b"#", b"~", b"^"])
            i = rng.randrange(len(b) + 1)
            b[i:i] = tok
        else:                                  # truncate
            if b:
                b = b[:rng.randrange(len(b))]
    return bytes(b[:max_len])


def http_wrap(raw):
    """Wrap a raw payload as a POST /eval request when it isn't HTTP already."""
    if raw.startswith((b"GET ", b"POST ", b"HTTP/", b"\r\n")):
        return raw
    return (b"POST /eval HTTP/1.1\r\nHost: fuzz\r\nContent-Length: %d\r\n\r\n"
            % len(raw)) + raw


class Engine:
    def __init__(self, binary, port, env):
        self.port = port
        self.proc = subprocess.Popen(
            [binary], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            env={**os.environ, "PORT": str(port), **env})
        time.sleep(0.4)
        if self.proc.poll() is not None:
            raise RuntimeError("engine failed to boot: %r" % self.proc.stderr.read())

    def alive(self):
        return self.proc.poll() is None

    def rss_kb(self):
        try:
            with open("/proc/%d/status" % self.proc.pid) as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        return int(line.split()[1])
        except OSError:
            pass
        return 0

    def stop(self):
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        err = self.proc.stderr.read().decode(errors="replace")
        return err


def send(port, data, timeout=2.0):
    """Send bytes, half-close, read whatever comes back. Returns bytes read."""
    try:
        s = socket.create_connection((HOST, port), timeout=timeout)
    except OSError:
        return b""
    out = b""
    try:
        s.settimeout(timeout)
        s.sendall(data)
        try:
            s.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            out += chunk
    except (socket.timeout, ConnectionResetError, BrokenPipeError):
        pass
    finally:
        s.close()
    return out


def shm_campaign(engine, path, rng, iterations):
    """Write garbage frames into the mailbox blocks and ring the doorbell."""
    fd = os.open(path, os.O_RDWR)
    try:
        import mmap
        slab = mmap.mmap(fd, 4096)
        bell = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        req_block, resp_block = 62, 63
        for i in range(iterations):
            mode = rng.randrange(0, 6)
            payload = bytes(rng.randrange(256) for _ in range(rng.randint(0, 55)))
            base = req_block * 64
            req_id = i + 1
            slab[base + 8] = mode
            slab[base + 9:base + 9 + len(payload)] = payload
            slab[base:base + 8] = struct.pack("<Q", req_id)
            bell.sendto(b"\x01", (HOST, 8082))
            time.sleep(0.001)
            if not engine.alive():
                return False, "engine died in SHM campaign at iteration %d" % i
        slab[resp_block * 64:resp_block * 64 + 64] = b"\xff" * 64  # poison response
        bell.close()
        slab.close()
    finally:
        os.close(fd)
    return True, ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", default="bin/rules-engine")
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--iterations", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=2026)
    ap.add_argument("--max-rss-growth-kb", type=int, default=8192)
    ap.add_argument("--shm", action="store_true",
                    help="also fuzz the Concrete SHM frame reader")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    env = {}
    shm_dir = None
    shm_path = None
    if args.shm:
        shm_dir = tempfile.mkdtemp(prefix="laroca-fuzz-")
        shm_path = os.path.join(shm_dir, "concrete.data")
        with open(shm_path, "wb") as f:
            f.write(b"\x00" * 4096)
        env = {"CONCRETE_SHM": shm_path, "CONCRETE_REQ_BLOCK": "62",
               "CONCRETE_RESP_BLOCK": "63", "RULES_SHM_PORT": "8082"}

    engine = Engine(args.binary, args.port, env)
    base_rss = engine.rss_kb()
    failures = []
    corpus = seed_corpus()
    last_raw = b""
    try:
        for i in range(args.iterations):
            if not engine.alive():
                failures.append("engine died at iteration %d, last input: %r"
                                % (i, last_raw[:200]))
                break
            if i < len(corpus):
                raw = corpus[i]
            else:
                raw = mutate(rng, rng.choice(corpus))
            last_raw = raw
            t0 = time.time()
            send(args.port, http_wrap(raw))
            elapsed = time.time() - t0
            if elapsed > 3.0:
                failures.append("hang (%.1fs) at iteration %d: %r" % (elapsed, i, raw[:60]))
                break
            if (i + 1) % 250 == 0:
                grew = engine.rss_kb() - base_rss
                print("  [%d/%d] rss growth %d KiB" % (i + 1, args.iterations, grew))
                if grew > args.max_rss_growth_kb:
                    failures.append("RSS grew %d KiB (> %d) at iteration %d"
                                    % (grew, args.max_rss_growth_kb, i))
                    break

        if not failures and args.shm:
            print("  fuzzing the SHM frame reader...")
            ok, why = shm_campaign(engine, shm_path, rng, min(args.iterations, 1000))
            if not ok:
                failures.append(why)
    finally:
        err = engine.stop()
        if shm_dir:
            shutil.rmtree(shm_dir, ignore_errors=True)

    if failures:
        print("FAIL: " + "; ".join(failures))
        if err:
            print("engine stderr:\n" + err)
        return 1
    print("PASS: %d inputs, no crash, no hang, no leak" % args.iterations)
    return 0


if __name__ == "__main__":
    sys.exit(main())
