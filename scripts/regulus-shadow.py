#!/usr/bin/env python3
"""Bounded, read-only Regulus sentinel. Emits NDJSON to stdout; never pages."""
import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import json
import math
from pathlib import Path
import re
import subprocess
import tempfile
import time

STEP = 30
MAX_GAP = 35
WINDOW = 120
HOLD = 60
MEM_WARN = 1_500_000_000
MEM_CRIT = 800_000_000
IO_WARN = .2
ALIASES = {'NodeSystemSaturation', 'KubeAPIErrorBudgetBurn'}
API = 'https://10.20.1.108:6443'
EDGE = 'https://bifrost.vinny.dev.br/'
SSH_TARGET = 'ubuntu@10.20.1.108'
PROC = ('LC_ALL=C awk \'/^MemAvailable:/ {print}\' /proc/meminfo && '
        'cat /proc/pressure/io /proc/pressure/memory && '
        'LC_ALL=C awk \'/^workingset_refault(_anon|_file)? / {print}\' /proc/vmstat')
METRICS = {'node_memory_MemAvailable_bytes': 'mem',
           'node_pressure_io_waiting_seconds_total': 'io',
           'node_pressure_memory_waiting_seconds_total': 'mem_psi_some_seconds',
           'node_pressure_memory_stalled_seconds_total': 'mem_psi_full_seconds',
           'node_vmstat_workingset_refault_anon': 'refault_anon',
           'node_vmstat_workingset_refault_file': 'refault_file'}


class Engine:
    def __init__(self, mem_warn=MEM_WARN, io_warn=IO_WARN):
        self.mem_warn, self.io_warn = mem_warn, io_warn
        self.pending = {}
        self.active = set()
        self.consecutive = {}
        self.io = deque()
        self.last = None
        self.io_fraction = None

    def io_window(self, t, io):
        if io is None or (self.io and (t - self.io[-1][0] > MAX_GAP or io < self.io[-1][1])):
            self.io.clear()
        if io is None:
            return None
        self.io.append((t, io))
        start = t - WINDOW
        while len(self.io) > 1 and self.io[1][0] <= start:
            self.io.popleft()
        a, av = self.io[0]
        if a > start:
            return None
        if a < start:
            b, bv = self.io[1]
            av += (bv-av) * (start-a) / (b-a)
        value = (io-av) / WINDOW
        # Scrape timestamps precede the proc read; clamp slight boundary jitter.
        return min(1., value) if 0 <= value <= 1.01 else None

    def tick(self, t, mem, io, ready=None, edge=None, aliases=(), diagnostics=None):
        if self.last is not None:
            if t <= self.last:
                raise ValueError('sample time must increase')
            if t - self.last > MAX_GAP:
                self.pending.clear()
                self.consecutive.clear()
        self.last = t
        mem = mem if mem is not None and math.isfinite(mem) and mem >= 0 else None
        io = io if io is not None and math.isfinite(io) and io >= 0 else None
        stall = self.io_fraction = self.io_window(t, io)
        changed, since = {}, {}

        def update(name, state, mode):
            if state is True:
                start = self.pending.setdefault(name, t)
                self.consecutive[name] = self.consecutive.get(name, 0) + 1
                eligible = (t-start >= HOLD if mode == 'hold' else
                            self.consecutive[name] >= mode)
                if eligible and name not in self.active:
                    self.active.add(name)
                    changed[name], since[name] = 'firing', start
            else:
                self.pending.pop(name, None)
                self.consecutive.pop(name, None)
                if state is False and name in self.active:
                    self.active.remove(name)
                    changed[name], since[name] = 'resolved', t

        warn = (False if mem is not None and mem >= self.mem_warn else
                None if mem is None or stall is None else stall >= self.io_warn)
        update('warning', warn, 'hold')
        update('critical', None if mem is None else mem < MEM_CRIT, 'hold')
        update('no_data', mem is None or io is None, 2)
        update('readyz', False if ready == 'ok' else True if ready in ('timeout', 'lost', 'unready') else None, 2)
        update('ingress526', True if edge == 526 else False if edge and 200 <= edge < 400 else None, 1)
        update('probe_no_data', ready == 'unauthorized' or ready == 'invalid' or edge == 0, 2)
        if not changed:
            return []
        return [{'group': 'regulus/availability', 'at': t, 'since': since,
                 'changed': changed, 'active': sorted(self.active),
                 'cascade_context': sorted(ALIASES & set(aliases)),
                 'mem_available_bytes': mem, 'io_some_120s_fraction': stall,
                 'readyz': ready, 'ingress_http': edge, 'diagnostics': diagnostics or {}}]


def parse_proc(wire):
    mem, = re.findall(r'^MemAvailable:\s+(\d+) kB$', wire, re.M)
    io, m_some = re.findall(r'^some .*\btotal=(\d+)$', wire, re.M)
    _, m_full = re.findall(r'^full .*\btotal=(\d+)$', wire, re.M)
    diag = {'mem_psi_some_seconds': int(m_some)/1e6, 'mem_psi_full_seconds': int(m_full)/1e6}
    for suffix, n in re.findall(r'^workingset_refault(_anon|_file)? (\d+)$', wire, re.M):
        diag['refault' + suffix] = int(n)
    return int(mem)*1024, int(io)/1e6, diag


def run(argv, timeout: float = 7):
    try:
        p = subprocess.run(argv, text=True, capture_output=True, timeout=timeout, check=False)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, '', ''
    except OSError:
        return 125, '', ''


def readyz(kubeconfig, drill=False):
    if drill:
        # Local subprocess exceeds its deadline; does not touch the live API.
        rc, out, err = run(['sleep', '2'], timeout=.5)
    else:
        rc, out, err = run(['kubectl', '--kubeconfig', str(kubeconfig), '--server', API,
                            '--request-timeout=5s', 'get', '--raw', '/readyz'])
    if rc == 0:
        return 'ok' if out.strip() == 'ok' else 'invalid'
    err = err.lower()
    if rc == 124 or 'timeout' in err or 'deadline exceeded' in err:
        return 'timeout'
    if 'unauthorized' in err or 'forbidden' in err:
        return 'unauthorized'
    if 'connection refused' in err or 'connection reset' in err or 'no route to host' in err:
        return 'lost'
    if 'serviceunavailable' in err or 'internal error' in err or 'internalerror' in err:
        return 'unready'
    return 'invalid'


def ingress():
    rc, out, _ = run(['curl', '--noproxy', '*', '--connect-timeout', '3', '--max-time', '5',
                      '-sS', '-o', '/dev/null', '-w', '%{http_code}', EDGE])
    return int(out) if rc == 0 and out.isdecimal() else 0


def host(key, known_hosts):
    rc, out, _ = run(['ssh', '-F', '/dev/null', '-nT', '-o', 'BatchMode=yes',
                      '-o', 'StrictHostKeyChecking=yes', '-o', 'IdentitiesOnly=yes',
                      '-o', 'ConnectTimeout=4', '-o', 'ClearAllForwardings=yes',
                      '-o', f'UserKnownHostsFile={known_hosts}', '-i', str(key),
                      '-p', '62222', SSH_TARGET, PROC])
    if rc == 0:
        try:
            return parse_proc(out)
        except ValueError:
            pass
    return None, None, {}


def live(count, drill):
    engine = Engine()
    home = Path.home()
    with tempfile.TemporaryDirectory(prefix='regulus-shadow-') as directory:
        key = Path(directory) / 'identity'
        rc, secret, _ = run(['with-op-token', 'op', 'read', 'op://Lab-IAC/Mercurio SSH/private key'], 12)
        if rc == 0 and secret.strip():
            key.touch(mode=0o600, exist_ok=False)
            key.write_text(secret.rstrip('\n') + '\n')
        del secret
        with ThreadPoolExecutor(max_workers=3) as pool:
            start, wall = time.monotonic(), time.time()
            for i in range(count):
                deadline = start + i * STEP
                time.sleep(max(0, deadline - time.monotonic()))
                sampled = wall + (time.monotonic()-start)
                h = pool.submit(host, key, home / '.ssh/known_hosts') if key.exists() else None
                r = pool.submit(readyz, home / '.kube/k3s-oci.yaml', drill)
                e = pool.submit(ingress)
                mem, io, diag = h.result() if h else (None, None, {})
                direct, edge = r.result(), e.result()
                changes = engine.tick(sampled, mem, io, direct, edge, diagnostics=diag)
                print(json.dumps({'mode': 'drill' if drill else 'shadow', 'observed_at': time.time(),
                                  'sample_at': sampled, 'mem': mem, 'io': io, 'readyz': direct,
                                  'ingress_http': edge, 'diagnostics': diag, 'events': changes}), flush=True)


def read_export(path):
    frames = {}
    with path.open() as f:
        for line in f:
            row = json.loads(line)
            signal = METRICS.get(row['metric']['__name__'])
            if not signal:
                continue
            for t, v in zip(row['timestamps'], row['values'], strict=True):
                frame = frames.setdefault(t/1000, {})
                if signal in frame and frame[signal] != v:
                    raise ValueError(f'ambiguous sample: {t} {signal}')
                frame[signal] = v if isinstance(v, (int, float)) and math.isfinite(v) else None
    return sorted(frames.items())


def replay(path, start, end, mem_warn, io_warn):
    engine = Engine(mem_warn, io_warn)
    rows = [(t, f) for t, f in read_export(path) if start <= t < end]
    if not rows:
        raise ValueError('no source rows in replay range')
    gaps = []
    firings = {name: 0 for name in ('warning', 'critical', 'no_data')}
    min_mem, max_stall, last_source = None, None, None
    for t, frame in rows + [(end, {})]:
        if last_source is not None and t-last_source > MAX_GAP:
            gaps.append([last_source, t])
            missing = last_source + STEP
            while missing < t-5:
                for event in engine.tick(missing, None, None):
                    print(json.dumps(event))
                    if event['changed'].get('no_data') == 'firing':
                        firings['no_data'] += 1
                missing += STEP
        if t == end:
            break
        last_source = t
        diag = {k: v for k, v in frame.items() if k not in ('mem', 'io')}
        events = engine.tick(t, frame.get('mem'), frame.get('io'), diagnostics=diag)
        for event in events:
            print(json.dumps(event))
            for key, state in event['changed'].items():
                firings[key] += state == 'firing'
        if frame.get('mem') is not None:
            min_mem = frame['mem'] if min_mem is None else min(min_mem, frame['mem'])
        if engine.io_fraction is not None:
            max_stall = engine.io_fraction if max_stall is None else max(max_stall, engine.io_fraction)
    print(json.dumps({'summary': {'raw_timestamps': len(rows), 'first': rows[0][0], 'last': rows[-1][0],
                                  'gaps': gaps, 'firings': firings, 'min_mem_bytes': min_mem,
                                  'max_io_120s': max_stall, 'mem_warn_bytes': mem_warn, 'io_warn': io_warn}}))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='mode', required=True)
    l = sub.add_parser('live')
    l.add_argument('--count', type=int, default=1, choices=range(1, 121), metavar='1..120')
    l.add_argument('--drill-readyz-timeout', action='store_true')
    r = sub.add_parser('replay')
    r.add_argument('export', type=Path)
    r.add_argument('--start', type=float, required=True)
    r.add_argument('--end', type=float, required=True)
    r.add_argument('--mem-warn', type=int, default=MEM_WARN)
    r.add_argument('--io-warn', type=float, default=IO_WARN)
    args = parser.parse_args()
    if args.mode == 'live':
        live(args.count, args.drill_readyz_timeout)
    else:
        replay(args.export, args.start, args.end, args.mem_warn, args.io_warn)


if __name__ == '__main__':
    main()
