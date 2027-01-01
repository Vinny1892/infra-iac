#!/usr/bin/env python3
"""Runner de capacidade da Regulus, fora da API do K3s (t_c0b5a66b).

Roda no Mercurio como servico de usuario (`regulus-capacity-runner.service`).
A cada 30 s (grade de 60 s + burst de 30 s):

* host: um `ssh` (ControlMaster) para ubuntu@vm-regulus, sem sudo, executa
  `collect.sh` por stdin: MemAvailable, PSI cpu/io/memoria, steal, vmstat,
  swap/zram, RSS/anon e cgroup do K3s, WS dos tres workloads (vmsingle,
  argocd application-controller, ai-memory) e o guard de swap dos pods;
* SLI externo da API, medido DAQUI (nao depende do vmsingle): latencia e
  resultado de `GET /readyz` e de um GET autenticado barato
  (`/api/v1/namespaces/kube-system`), com TLS e cert de cliente do kubeconfig;
* a cada 60 s, contagem de locks/Kine no journal do k3s numa janela contigua;
* a cada 5 min, heap Go do processo K3s (`go_gc_heap_live_bytes` etc.) via
  `/metrics` -- ESTE e dependente da API, por isso e guardado (so com readyz ok
  e MemAvailable >= 1,5 GB) e marcado como auxiliar, nunca como SLI.

Nada aqui escreve na Regulus, muda limite/request/zram ou usa credencial nova:
reusa a chave `op://Lab-IAC/Mercurio SSH` (lida uma vez, em tmpfs 0700) e o
kubeconfig que o Mercurio ja tem. Saida: NDJSON diario em
~/.local/state/regulus-capacity, retencao de 15 dias. Sem imputar zero: amostra
que falha vira registro com `ok=false`.

Subcomandos: `run` (servico), `once` (um tick, para teste), `report`
(cobertura e quantis offline sobre o NDJSON).
"""
import argparse
import base64
import datetime as dt
import glob
import json
import math
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOST = os.environ.get('REGULUS_HOST', '10.20.1.108')
SSH_PORT = os.environ.get('REGULUS_SSH_PORT', '62222')
SSH_USER = 'ubuntu'
KEY_REF = 'op://Lab-IAC/Mercurio SSH/private key'
STEP = 30
RETENTION_DAYS = 15
HEAP_EVERY = 300
HEAP_KEYS = ('go_gc_heap_live_bytes', 'go_memstats_heap_inuse_bytes', 'go_memstats_heap_alloc_bytes',
             'go_memstats_next_gc_bytes', 'process_resident_memory_bytes', 'go_gc_gogc_percent')
GATE_MEM_BYTES = 1_500_000_000
SLI_PATHS = {'readyz': '/readyz', 'auth_get': '/api/v1/namespaces/kube-system'}


# ---------------------------------------------------------------- parsing

def parse_collect(text):
    """Converte a saida `chave valor...` do collect.sh em dict. Levanta ValueError se truncada."""
    d = {'mem': {}, 'psi': {}, 'vm': {}, 'swap': [], 'zram': {}, 'k3s': {}, 'k3s_cg': {},
         'kubepods': {}, 'wl': {}, 'journal': None}
    ended = False
    for line in text.splitlines():
        f = line.split()
        if not f:
            continue
        k = f[0]
        if k == 'now':
            d['remote_now'] = float(f[1])
        elif k == 'boot_id':
            d['boot_id'] = f[1]
        elif k == 'btime':
            d['btime'] = int(f[1])
        elif k == 'mem':
            d['mem'][f[1]] = int(f[2]) * 1024
        elif k == 'psi':
            d['psi'][f'{f[1]}_{f[2]}_us'] = int(f[3])
        elif k == 'cpu':
            names = ('user', 'nice', 'system', 'idle', 'iowait', 'irq', 'softirq', 'steal')
            d['cpu'] = dict(zip(names, map(int, f[1:9])))
        elif k == 'vm':
            d['vm'][f[1]] = int(f[2])
        elif k == 'swap':
            d['swap'].append({'dev': f[1], 'type': f[2], 'size_kib': int(f[3]), 'used_kib': int(f[4])})
        elif k == 'zram':
            d['zram'][f[1]] = list(map(int, f[2:]))
        elif k == 'k3s_unit':
            d['k3s']['pid'] = int(f[1] or 0)
            d['k3s']['nrestarts'] = int(f[2]) if len(f) > 2 and f[2].isdigit() else None
        elif k == 'k3s_proc':
            d['k3s'][f[1]] = int(f[2]) * 1024
        elif k == 'k3s_start':
            d['k3s']['starttime_ticks'] = int(f[1])
        elif k == 'k3s_cg':
            d['k3s_cg'][f[1]] = None if f[2] == 'NA' else int(f[2])
        elif k == 'kubepods':
            d['kubepods'][f[1]] = f[2]
        elif k == 'rediscover':
            d['rediscover'] = True
        elif k == 'wl':
            w = d['wl'].setdefault(f[1], {})
            if f[2] == 'missing':
                w['missing'] = True
            elif f[2] == 'path':
                w['path'] = f[3]
            else:
                v = f[3] if len(f) > 3 else 'NA'
                w[f[2]] = v if not re.fullmatch(r'\d+', v) else int(v)
        elif k == 'journal_rc':
            d['journal_rc'] = int(f[1])
        elif k == 'journal':
            d['journal'] = {a.split('=')[0]: int(a.split('=')[1]) for a in f[1:]}
        elif k == 'end':
            ended = True
    if not ended or 'MemAvailable' not in d['mem'] or 'cpu' not in d:
        raise ValueError('coleta truncada')
    for w in d['wl'].values():
        cur, inact = w.get('memory.current'), w.get('inactive_file')
        if isinstance(cur, int) and isinstance(inact, int):
            w['ws'] = max(0, cur - inact)  # definicao cAdvisor de working set
    # journal so vale se o journalctl terminou (0 = achou, 1 = nada casou)
    if d['journal'] is not None and d.get('journal_rc') not in (0, 1):
        d['journal'] = None
    return d


def parse_metrics(lines):
    out = {}
    for line in lines:
        for key in HEAP_KEYS:
            if line.startswith(key + ' '):
                out[key] = float(line.split()[1])
    return out


# ---------------------------------------------------------------- runtime

class Runner:
    def __init__(self, state_dir, runtime_dir, kubeconfig):
        self.state_dir = Path(state_dir)
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.rt = Path(runtime_dir)
        self.kubeconfig = Path(kubeconfig)
        self.targets = {}
        self.jcursor = None
        self.last_heap = 0.0
        self.last_host = None
        self.last_readyz = None
        self.key = self.rt / 'identity'
        self.known_hosts = Path.home() / '.ssh/known_hosts'
        self.script = (HERE / 'collect.sh').read_text()
        self._load_key()
        self.ctx, self.server = self._tls_from_kubeconfig()

    def _load_key(self):
        if self.key.exists():
            return
        rc = subprocess.run(['with-op-token', 'op', 'read', KEY_REF], capture_output=True, text=True, timeout=30)
        if rc.returncode != 0 or not rc.stdout.strip():
            raise SystemExit('nao foi possivel ler a chave SSH do cofre')
        fd = os.open(self.key, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as fh:
            fh.write(rc.stdout.rstrip('\n') + '\n')

    def _tls_from_kubeconfig(self):
        text = self.kubeconfig.read_text()

        def field(name):
            m = re.search(rf'^\s*{name}:\s*(\S+)', text, re.M)
            return m.group(1) if m else None
        server = field('server')
        ca, crt, key = (base64.b64decode(field(n)) for n in
                        ('certificate-authority-data', 'client-certificate-data', 'client-key-data'))
        files = {}
        for name, data in (('ca.crt', ca), ('client.crt', crt), ('client.key', key)):
            p = self.rt / name
            fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, 'wb') as fh:
                fh.write(data)
            files[name] = p
        ctx = ssl.create_default_context(cafile=str(files['ca.crt']))
        ctx.load_cert_chain(str(files['client.crt']), str(files['client.key']))
        return ctx, server.rstrip('/')

    def ssh_cmd(self, remote):
        return ['ssh', '-F', '/dev/null', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
                '-o', f'UserKnownHostsFile={self.known_hosts}', '-o', 'IdentitiesOnly=yes',
                '-o', 'ConnectTimeout=8', '-o', 'ServerAliveInterval=10', '-o', 'ClearAllForwardings=yes',
                '-o', 'ControlMaster=auto', '-o', f'ControlPath={self.rt}/cm', '-o', 'ControlPersist=300',
                '-i', str(self.key), '-p', SSH_PORT, f'{SSH_USER}@{HOST}', remote]

    def collect_host(self, jwin):
        tg = ';'.join(f'{k}={v}' for k, v in self.targets.items())
        args = [tg, str(jwin[0]) if jwin else '', str(jwin[1]) if jwin else '']
        remote = 'bash -s -- ' + ' '.join("'" + a.replace("'", '') + "'" for a in args)
        t0 = time.monotonic()
        try:
            p = subprocess.run(self.ssh_cmd(remote), input=self.script, capture_output=True, text=True, timeout=20)
        except subprocess.TimeoutExpired:
            return {'ok': False, 'err': 'timeout', 'dur_ms': round((time.monotonic() - t0) * 1000)}
        dur = round((time.monotonic() - t0) * 1000)
        if p.returncode != 0:
            return {'ok': False, 'err': f'rc={p.returncode}', 'stderr': p.stderr.strip()[-160:], 'dur_ms': dur}
        try:
            d = parse_collect(p.stdout)
        except (ValueError, IndexError) as exc:
            return {'ok': False, 'err': f'parse:{exc}', 'dur_ms': dur}
        for n, w in d['wl'].items():
            if 'path' in w:
                self.targets[n] = w['path']
        d.update(ok=True, dur_ms=dur)
        return d

    def probe(self, name):
        url = self.server + SLI_PATHS[name]
        t0 = time.monotonic()
        try:
            with urllib.request.urlopen(urllib.request.Request(url), timeout=10, context=self.ctx) as r:
                body = r.read(65536)
                code = r.status
            ok = code == 200 and (name != 'readyz' or body.strip() == b'ok')
            return {'ok': ok, 'code': code, 'ms': round((time.monotonic() - t0) * 1000, 1)}
        except urllib.error.HTTPError as e:
            return {'ok': False, 'code': e.code, 'ms': round((time.monotonic() - t0) * 1000, 1)}
        except Exception as e:  # timeout, reset, TLS: classe do erro, sem payload
            return {'ok': False, 'code': 0, 'err': type(e).__name__, 'ms': round((time.monotonic() - t0) * 1000, 1)}

    def heap(self):
        req = urllib.request.Request(self.server + '/metrics')
        t0 = time.monotonic()
        try:
            with urllib.request.urlopen(req, timeout=15, context=self.ctx) as r:
                vals = parse_metrics(line.decode('utf-8', 'replace') for line in r)
            return {'ok': bool(vals), 'ms': round((time.monotonic() - t0) * 1000), **vals}
        except Exception as e:
            return {'ok': False, 'err': type(e).__name__}

    def tick(self, sched, pool):
        jwin = None
        if int(sched) % 60 == 0:
            until = int(sched)
            since = self.jcursor if self.jcursor and until - self.jcursor <= 900 else until - 60
            jwin = (since, until)
        fh = pool.submit(self.collect_host, jwin)
        fr = pool.submit(self.probe, 'readyz')
        fa = pool.submit(self.probe, 'auth_get')
        rec = {'v': 1, 'sched': sched, 'ts': time.time(), 'host': fh.result(),
               'sli': {'readyz': fr.result(), 'auth_get': fa.result()}}
        h = rec['host']
        if jwin and h.get('ok') and h.get('journal') is not None:
            rec['journal_win'] = list(jwin)
            self.jcursor = jwin[1]
        mem_ok = h.get('ok') and h['mem'].get('MemAvailable', 0) >= GATE_MEM_BYTES
        if sched - self.last_heap >= HEAP_EVERY and rec['sli']['readyz']['ok'] and mem_ok:
            rec['heap'] = self.heap()
            self.last_heap = sched
        return rec

    def write(self, rec):
        day = dt.datetime.fromtimestamp(rec['sched'], dt.UTC).strftime('%Y-%m-%d')
        with open(self.state_dir / f'{day}.ndjson', 'a') as fh:
            fh.write(json.dumps(rec, separators=(',', ':')) + '\n')
        (self.state_dir / 'heartbeat').write_text(f"{rec['sched']}\n")

    def prune(self):
        cut = (dt.datetime.now(dt.UTC) - dt.timedelta(days=RETENTION_DAYS)).strftime('%Y-%m-%d')
        for p in self.state_dir.glob('*.ndjson'):
            if p.stem < cut:
                p.unlink()

    def run(self, count=None):
        """Ticks alinhados em multiplos de STEP (UTC). Tick atrasado nao e
        recuperado nem duplicado: o slot perdido fica como buraco (cobertura)."""
        n = 0
        with ThreadPoolExecutor(max_workers=3) as pool:
            while count is None or n < count:
                sched = (math.floor(time.time() / STEP) + 1) * STEP
                time.sleep(max(0.0, sched - time.time()))
                rec = self.tick(sched, pool)
                self.write(rec)
                print(json.dumps({'sched': rec['sched'], 'host_ok': rec['host'].get('ok'),
                                  'readyz': rec['sli']['readyz'], 'auth_get': rec['sli']['auth_get'],
                                  'heap': 'heap' in rec}), flush=True)
                n += 1
                if n % 120 == 0:
                    self.prune()


# ---------------------------------------------------------------- report

def q_linear(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    pos = (len(xs) - 1) * q
    lo = math.floor(pos)
    hi = min(lo + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (pos - lo)


def q_nearest(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    return xs[max(0, math.ceil(q * len(xs)) - 1)]


def load(paths, start, end):
    recs = []
    for p in paths:
        with open(p) as fh:
            for line in fh:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if start <= r['sched'] < end:
                    recs.append(r)
    recs.sort(key=lambda r: r['sched'])
    return recs


def rates(recs, span=60):
    """Taxas por janela de `span` s entre amostras validas do mesmo boot, sem cruzar buraco/reset."""
    out = []
    by_t = {r['sched']: r for r in recs if r['host'].get('ok')}
    for t, r in by_t.items():
        p = by_t.get(t - span)
        if not p or p['host']['boot_id'] != r['host']['boot_id']:
            continue
        a, b = p['host'], r['host']
        dt_us = (b['remote_now'] - a['remote_now']) * 1e6
        if dt_us <= 0:
            continue
        row = {'t': t, 'mem_avail': b['mem']['MemAvailable']}
        for k in ('cpu_some', 'io_some', 'io_full', 'memory_some', 'memory_full'):
            key = f'{k}_us'
            if key in a['psi'] and key in b['psi'] and b['psi'][key] >= a['psi'][key]:
                row[f'psi_{k}'] = 100 * (b['psi'][key] - a['psi'][key]) / dt_us
        ca, cb = a['cpu'], b['cpu']
        tot = sum(cb.values()) - sum(ca.values())
        if tot > 0:
            row['steal'] = 100 * (cb['steal'] - ca['steal']) / tot
            row['idle'] = 100 * ((cb['idle'] + cb['iowait']) - (ca['idle'] + ca['iowait'])) / tot
        out.append(row)
    return out


def report(recs, start, end):
    n60 = int((end - start) // 60)
    n30 = int((end - start) // 30)
    ok = [r for r in recs if r['host'].get('ok')]
    slots60 = {int(r['sched'] // 60) for r in ok}
    slots30 = {int(r['sched'] // 30) for r in ok}
    cov = {'host_60s': len(slots60) / n60 if n60 else None, 'host_30s': len(slots30) / n30 if n30 else None}
    for name in ('vmsingle', 'argocd-application-controller', 'ai-memory'):
        s60 = {int(r['sched'] // 60) for r in ok if 'ws' in r['host']['wl'].get(name, {})}
        s30 = {int(r['sched'] // 30) for r in ok if 'ws' in r['host']['wl'].get(name, {})}
        cov[f'ws_{name}_60s'] = len(s60) / n60 if n60 else None
        cov[f'ws_{name}_30s'] = len(s30) / n30 if n30 else None
    for s in SLI_PATHS:
        att = {int(r['sched'] // 60) for r in recs if r['sli'][s].get('code') is not None}
        cov[f'sli_{s}_attempted_60s'] = len(att) / n60 if n60 else None
    jmin = set()
    for r in recs:
        if 'journal_win' in r:
            a, b = r['journal_win']
            jmin.update(range(int(a // 60), int(b // 60)))
    cov['journal_60s'] = len(jmin & set(range(int(start // 60), int(end // 60)))) / n60 if n60 else None

    rr = rates(recs, 60)
    qs = {}
    for k in ('psi_cpu_some', 'psi_io_some', 'psi_memory_some', 'steal'):
        xs = [r[k] for r in rr if k in r]
        qs[k] = {'n': len(xs), 'p95_linear': q_linear(xs, .95), 'p95_nearest': q_nearest(xs, .95),
                 'p99_linear': q_linear(xs, .99), 'p99_nearest': q_nearest(xs, .99), 'max': max(xs, default=None)}
    mem = [r['host']['mem']['MemAvailable'] for r in ok]
    mib = 1024 * 1024
    memq = {'n': len(mem), 'min_mib': min(mem, default=0) / mib,
            'p05_nearest_mib': (q_nearest(mem, .05) or 0) / mib,
            'samples_below_1536MiB': sum(m < 1536 * mib for m in mem),
            'samples_below_1.5GB': sum(m < GATE_MEM_BYTES for m in mem)}
    ws = {}
    for name in ('vmsingle', 'argocd-application-controller', 'ai-memory'):
        xs = [r['host']['wl'][name]['ws'] / mib for r in ok if 'ws' in r['host']['wl'].get(name, {})]
        peaks = [r['host']['wl'][name].get('memory.peak') for r in ok if name in r['host']['wl']]
        peaks = [p for p in peaks if isinstance(p, int)]
        ws[name] = {'n': len(xs), 'p95_nearest': q_nearest(xs, .95), 'p99_nearest': q_nearest(xs, .99),
                    'max_sampled': max(xs, default=None),
                    'memory_peak_mib_last': peaks[-1] / mib if peaks else None}
    sli = {}
    for s in SLI_PATHS:
        vals = [r['sli'][s] for r in recs]
        lat = [v['ms'] for v in vals if v.get('ok')]
        sli[s] = {'n': len(vals), 'ok_ratio': (sum(v.get('ok', False) for v in vals) / len(vals)) if vals else None,
                  'p50_ms': q_nearest(lat, .5), 'p99_ms': q_nearest(lat, .99), 'max_ms': max(lat, default=None),
                  'failures': sum(not v.get('ok') for v in vals)}
    jt = {}
    for r in recs:
        for k, v in ((r['host'].get('journal') or {}) if 'journal_win' in r else {}).items():
            jt[k] = jt.get(k, 0) + v
    heap = [r['heap'] for r in recs if r.get('heap', {}).get('ok')]
    hl = [h['go_gc_heap_live_bytes'] / mib for h in heap if 'go_gc_heap_live_bytes' in h]
    k3s_anon = [r['host']['k3s'].get('RssAnon', 0) / mib for r in ok if r['host']['k3s'].get('RssAnon')]
    guard = sorted({r['host']['kubepods'].get('swap.max') for r in ok})
    return {'window': [start, end], 'records': len(recs), 'coverage': cov, 'quantile_method_gate': 'nearest-rank',
            'psi_steal_60s': qs, 'mem_available': memq, 'ws_mib': ws, 'sli_external': sli,
            'journal_counts': jt, 'k3s': {'heap_live_mib_n': len(hl), 'heap_live_mib_max': max(hl, default=None),
                                          'heap_live_mib_min': min(hl, default=None),
                                          'rss_anon_mib_max': max(k3s_anon, default=None)},
            'kubepods_swap_max_seen': guard}


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)
    for c in ('run', 'once'):
        s = sub.add_parser(c)
        s.add_argument('--state-dir', default=str(Path.home() / '.local/state/regulus-capacity'))
        s.add_argument('--kubeconfig', default=str(Path.home() / '.kube/k3s-oci.yaml'))
        if c == 'once':
            s.add_argument('--count', type=int, default=1)
    r = sub.add_parser('report')
    r.add_argument('--state-dir', default=str(Path.home() / '.local/state/regulus-capacity'))
    r.add_argument('--start', type=float, required=True)
    r.add_argument('--end', type=float, required=True)
    a = ap.parse_args()
    if a.cmd == 'report':
        recs = load(sorted(glob.glob(os.path.join(a.state_dir, '*.ndjson'))), a.start, a.end)
        print(json.dumps(report(recs, a.start, a.end), indent=2, ensure_ascii=False))
        return
    rt = os.environ.get('RUNTIME_DIRECTORY')
    tmp = None
    if not rt:
        tmp = tempfile.mkdtemp(prefix='rcap-', dir=os.environ.get('XDG_RUNTIME_DIR') or None)
        rt = tmp
    os.chmod(rt, 0o700)
    try:
        Runner(a.state_dir, rt, a.kubeconfig).run(None if a.cmd == 'run' else a.count)
    finally:
        if tmp:
            subprocess.run(['ssh', '-o', f'ControlPath={tmp}/cm', '-p', SSH_PORT, '-O', 'exit',
                            f'{SSH_USER}@{HOST}'],
                           capture_output=True, timeout=10, check=False)
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    sys.exit(main())
