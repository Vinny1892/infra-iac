from pathlib import Path
import runpy
from types import SimpleNamespace
import unittest

try:
    s = SimpleNamespace(**runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/regulus-shadow.py')))
except FileNotFoundError:
    s = SimpleNamespace()


class ShadowTest(unittest.TestCase):
    def setUp(self):
        self.assertTrue(hasattr(s, 'Engine'), 'sentinela independente ainda não existe')
        self.engine = s.Engine()

    def tick(self, t, mem: int | None = 1_499_999_999, stall=.2, ready='ok', edge: int | None = 200, aliases=()):
        return self.engine.tick(t, mem, t * stall, ready, edge, aliases)

    def test_warning_requires_two_minute_window_then_one_minute(self):
        self.assertEqual([self.tick(t) for t in range(0, 180, 30)], [[]] * 6)
        self.assertEqual(self.tick(180)[0]['changed'], {'warning': 'firing'})
        self.assertEqual(self.tick(210), [])

    def test_critical_does_not_require_io_and_decimal_boundary(self):
        for t in range(0, 90, 30):
            self.assertEqual(self.tick(t, mem=800_000_000, stall=0), [])
        for t in (90, 120):
            self.assertEqual(self.tick(t, mem=799_999_999, stall=0), [])
        self.assertEqual(self.tick(150, mem=799_999_999, stall=0)[0]['changed'], {'critical': 'firing'})
        self.assertEqual(self.tick(180, mem=800_000_000, stall=0)[0]['changed'], {'critical': 'resolved'})

    def test_no_data_is_not_zero_does_not_clear_open_pressure(self):
        for t in range(0, 210, 30):
            self.tick(t)
        self.assertEqual(self.tick(210, mem=None), [])
        event = self.tick(240, mem=None)[0]
        self.assertEqual(event['changed'], {'no_data': 'firing'})
        self.assertIn('warning', event['active'])
        self.assertEqual(self.tick(270, mem=1_500_000_000)[0]['changed'], {'no_data': 'resolved', 'warning': 'resolved'})

    def test_noise_and_strict_warning_comparator(self):
        for t in range(0, 300, 30):
            self.assertEqual(self.tick(t, mem=1_500_000_000), [])
        for t in range(300, 540, 30):
            self.assertEqual(self.tick(t, mem=1_400_000_000 if t % 60 == 0 else 1_600_000_000), [])

    def test_io_gap_and_counter_reset_do_not_fabricate_warning(self):
        for t in (0, 30, 60, 120, 150, 180):
            self.assertEqual(self.tick(t), [])
        self.assertEqual(self.engine.tick(210, 1_000_000_000, 0, 'ok', 200), [])
        for t in (240, 270, 300):
            self.assertEqual(self.engine.tick(t, 1_000_000_000, (t-210)*.2, 'ok', 200), [])

    def test_routes_separate_and_aliases_are_context_only(self):
        # Healthy memory so this fixture exercises only the impact routes.
        def probe(t, **kwargs):
            return self.tick(t, mem=2_000_000_000, **kwargs)

        self.assertEqual(probe(0, ready='timeout'), [])
        events = probe(30, ready='timeout', edge=526, aliases=('NodeSystemSaturation', 'KubeAPIErrorBudgetBurn'))
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]['changed'], {'readyz': 'firing', 'ingress526': 'firing'})
        self.assertEqual(len(events[0]['cascade_context']), 2)
        self.assertEqual(probe(60, ready='timeout', edge=526), [])
        self.assertEqual(probe(90, ready='ok', edge=None)[0]['changed'], {'readyz': 'resolved'})
        self.assertEqual(probe(120, edge=200)[0]['changed'], {'ingress526': 'resolved'})
        self.assertEqual(probe(150, ready='unauthorized', edge=503), [])
        self.assertEqual(probe(180, ready='unauthorized', edge=503)[0]['changed'], {'probe_no_data': 'firing'})

    def test_proc_parses_bytes_and_diagnostics(self):
        wire = 'MemAvailable:   1000000 kB\nsome avg10=4 total=2000000\nfull avg10=1 total=1\nsome avg10=5 total=3000000\nfull avg10=1 total=4000000\nworkingset_refault_anon 2\nworkingset_refault_file 9\n'
        self.assertEqual(s.parse_proc(wire), (1024000000, 2., {'mem_psi_some_seconds':3., 'mem_psi_full_seconds':4., 'refault_anon':2, 'refault_file':9}))


if __name__ == '__main__':
    unittest.main()
