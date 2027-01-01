"""Testes offline do runner de capacidade da Regulus (t_c0b5a66b). Sem rede."""
import copy
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('runner', ROOT / 'scripts/regulus-capacity/runner.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
SAMPLE = (Path(__file__).parent / 'collect-sample.txt').read_text()
MIB = 1024 * 1024


def rec(t, host, readyz=True, journal=False):
    r = {'v': 1, 'sched': t, 'ts': t, 'host': host,
         'sli': {'readyz': {'ok': readyz, 'code': 200 if readyz else 0, 'ms': 10.0},
                 'auth_get': {'ok': True, 'code': 200, 'ms': 12.0}}}
    if journal:
        r['journal_win'] = [t - 60, t]
    return r


class ParseTest(unittest.TestCase):
    def test_real_sample(self):
        d = runner.parse_collect(SAMPLE)
        self.assertEqual(d['mem']['MemAvailable'], 2609992 * 1024)  # kB do kernel -> bytes
        self.assertIn('cpu_some_us', d['psi'])
        self.assertEqual(set(d['wl']), {'vmsingle', 'argocd-application-controller', 'ai-memory'})
        for w in d['wl'].values():
            self.assertEqual(w['ws'], w['memory.current'] - w['inactive_file'])
        self.assertEqual(d['kubepods']['swap.max'], 'max')
        self.assertIsNotNone(d['journal'])
        self.assertGreater(d['k3s']['RssAnon'], 0)

    def test_truncated_is_rejected(self):
        with self.assertRaises(ValueError):
            runner.parse_collect(SAMPLE.replace('end 1', ''))

    def test_journal_failure_is_not_zero(self):
        broken = SAMPLE.replace('journal_rc 0', 'journal_rc 124').replace('journal_rc 1', 'journal_rc 124')
        self.assertIsNone(runner.parse_collect(broken)['journal'])

    def test_missing_workload_has_no_ws(self):
        txt = '\n'.join(line for line in SAMPLE.splitlines() if not line.startswith('wl ai-memory'))
        d = runner.parse_collect(txt + '\nwl ai-memory missing\n')
        self.assertTrue(d['wl']['ai-memory']['missing'])
        self.assertNotIn('ws', d['wl']['ai-memory'])

    def test_metrics_filter(self):
        out = runner.parse_metrics(['# HELP x', 'go_gc_heap_live_bytes 6.8e+08', 'go_gc_heap_live_bytes_x 1',
                                    'process_resident_memory_bytes 1.7e9'])
        self.assertEqual(out, {'go_gc_heap_live_bytes': 6.8e8, 'process_resident_memory_bytes': 1.7e9})


class ReportTest(unittest.TestCase):
    def series(self, n, step=30, t0=1_800_000_000, gap=()):
        base = runner.parse_collect(SAMPLE)
        base['ok'] = True
        out = []
        for i in range(n):
            t = t0 + i * step
            if i in gap:
                out.append(rec(t, {'ok': False, 'err': 'timeout'}))
                continue
            h = copy.deepcopy(base)
            h['remote_now'] = float(t)
            h['psi']['cpu_some_us'] += i * 6_000_000   # 20% de 30 s por tick
            h['psi']['io_some_us'] += i * 1_500_000    # 5%
            c = h['cpu']
            c['user'] += i * 50
            c['idle'] += i * 48
            c['steal'] += i * 2                         # 2 de 100 jiffies = 2%
            out.append(rec(t, h, journal=(t % 60 == 0)))
        return out

    def test_full_coverage_and_rates(self):
        t0 = 1_800_000_000
        recs = self.series(120, t0=t0)
        rep = runner.report(recs, t0, t0 + 3600)
        self.assertAlmostEqual(rep['coverage']['host_60s'], 1.0)
        self.assertAlmostEqual(rep['coverage']['host_30s'], 1.0)
        self.assertAlmostEqual(rep['coverage']['ws_vmsingle_30s'], 1.0)
        self.assertAlmostEqual(rep['psi_steal_60s']['psi_cpu_some']['p95_nearest'], 20.0, places=3)
        self.assertAlmostEqual(rep['psi_steal_60s']['psi_io_some']['p99_linear'], 5.0, places=3)
        self.assertAlmostEqual(rep['psi_steal_60s']['steal']['max'], 2.0, places=3)
        self.assertEqual(rep['quantile_method_gate'], 'nearest-rank')
        self.assertGreater(rep['coverage']['journal_60s'], 0.95)

    def test_gaps_reduce_coverage_and_are_not_imputed(self):
        t0 = 1_800_000_000
        gap = set(range(10, 20))  # 5 min sem host
        recs = self.series(120, t0=t0, gap=gap)
        rep = runner.report(recs, t0, t0 + 3600)
        self.assertAlmostEqual(rep['coverage']['host_30s'], 110 / 120)
        self.assertAlmostEqual(rep['coverage']['host_60s'], 55 / 60)
        # taxa nao cruza o buraco: so pares separados por exatamente 60 s, ambos validos
        self.assertEqual(rep['psi_steal_60s']['psi_cpu_some']['n'], 120 - 2 - 10 - 2)

    def test_reboot_breaks_rate_pairs(self):
        t0 = 1_800_000_000
        recs = self.series(10, t0=t0)
        for r in recs[5:]:
            r['host']['boot_id'] = 'other'
        rr = runner.rates(recs, 60)
        self.assertEqual(len(rr), 6)  # 3 pares antes + 3 depois, nenhum atravessando o boot

    def test_quantile_methods_differ_in_tail(self):
        xs = list(range(1, 11))
        self.assertAlmostEqual(runner.q_linear(xs, .95), 9.55)
        self.assertEqual(runner.q_nearest(xs, .95), 10)
        self.assertEqual(runner.q_nearest([5], .95), 5)

    def test_mem_gate_counts(self):
        t0 = 1_800_000_000
        recs = self.series(4, t0=t0)
        recs[1]['host']['mem']['MemAvailable'] = 1400 * MIB
        rep = runner.report(recs, t0, t0 + 120)
        self.assertEqual(rep['mem_available']['samples_below_1536MiB'], 1)
        self.assertEqual(rep['mem_available']['samples_below_1.5GB'], 1)


class ReadOnlyContractTest(unittest.TestCase):
    """O coletor nao pode escrever no host nem pedir privilegio."""

    def test_collect_has_no_privilege_or_writes(self):
        src = (ROOT / 'scripts/regulus-capacity/collect.sh').read_text()
        code = '\n'.join(line for line in src.splitlines() if not line.lstrip().startswith('#'))
        for bad in ('sudo', 'swapoff', 'swapon', 'zramctl', 'tee ', 'systemctl restart', 'systemctl stop',
                    'kubectl', '> /sys', '>/sys', '> /proc', '>/proc', '/etc/'):
            self.assertNotIn(bad, code, bad)

    def test_runner_never_calls_sudo(self):
        src = (ROOT / 'scripts/regulus-capacity/runner.py').read_text()
        self.assertNotIn("'sudo'", src)


if __name__ == '__main__':
    unittest.main()
