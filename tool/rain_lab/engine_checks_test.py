import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('engine_checks', Path(__file__).with_name('engine_checks.py'))
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

FINGERPRINT = {'git_head': 'a' * 40, 'sha256': 'b' * 64, 'file_count': 9}
LISTED_TESTS = 'TestInboundVless_XHTTP\nTestSoakMixedSessionsUnderFaults\n'


class EngineChecksTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.target = self.root / 'engine'
        for relative in ('transport/xhttp', 'transport/xdrive', 'transport/muxcool',
                         'transport/tlsmirror', 'listener/inbound', 'third_party/smux'):
            (self.target / relative).mkdir(parents=True)
        (self.target / 'go.mod').write_text('module engine\n')
        (self.target / 'go.sum').write_text('\n')
        (self.target / 'third_party/smux/go.mod').write_text('module smux\n')
        (self.target / 'third_party/smux/go.sum').write_text('\n')
        self.output = self.root / 'out'
        self.real_source_fingerprint = gate.source_fingerprint
        fingerprint = patch.object(gate, 'source_fingerprint', return_value=dict(FINGERPRINT))
        fingerprint.start()
        self.addCleanup(fingerprint.stop)

    def recorder(self, codes=(), error_at=None, error=None, listed=LISTED_TESTS):
        calls = []

        def invoke(argv, **kwargs):
            calls.append((argv, kwargs))
            if error_at is not None and len(calls) == error_at:
                raise error
            if '-list' in argv:
                return types.SimpleNamespace(returncode=0, stdout=listed, stderr='')
            return types.SimpleNamespace(returncode=codes[len(calls) - 1] if len(calls) <= len(codes) else 0)

        return calls, invoke

    @staticmethod
    def run_calls(calls):
        return [call for call in calls if '-list' not in call[0]]

    def status(self):
        return json.loads((self.output / gate.STATUS_FILE).read_text())

    def test_passed_run_persists_exact_commands_and_fingerprint(self):
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 0)
        payload = self.status()
        self.assertEqual(payload['status'], 'passed')
        self.assertEqual(payload['fingerprint'], FINGERPRINT)
        self.assertEqual(payload['fingerprint_after'], FINGERPRINT)
        self.assertIsNotNone(payload['completed_utc'])
        actual = self.run_calls(calls)
        self.assertEqual(len(actual), 3)
        self.assertEqual(actual[0][0], [
            'go', 'test', '-race', '-tags', 'with_gvisor', '-count=3', '-timeout', '600s',
            './transport/xhttp/', './transport/xdrive/', './transport/muxcool/', './transport/tlsmirror/'])
        self.assertEqual(actual[1][0], ['go', 'test', '-race', '-count=100', '-timeout', '60s', './...'])
        self.assertEqual(actual[1][1]['cwd'], str((self.target / 'third_party/smux').resolve()))
        self.assertEqual(actual[0][1]['timeout'], 600 + gate.GRACE_SECONDS)
        self.assertEqual(calls[2][0], [
            'go', 'test', '-tags', 'with_gvisor', '-list', '^TestInboundVless_XHTTP$',
            './listener/inbound/'])
        self.assertEqual(actual[2][0], [
            'go', 'test', '-race', '-tags', 'with_gvisor', '-run', '^TestInboundVless_XHTTP$',
            '-count=3', '-timeout', '600s', './listener/inbound/'])
        for check, (argv, _) in zip(payload['checks'], actual):
            self.assertEqual(check['argv'], argv)
            self.assertEqual(check['returncode'], 0)
            self.assertEqual(check['status'], 'passed')
            self.assertIsInstance(check['duration_seconds'], float)
            self.assertTrue((self.output / check['log']).exists())
        self.assertTrue((self.output / payload['checks'][2]['preflight_log']).exists())

    def test_nonzero_check_fails_run_and_stops_later_checks(self):
        calls, invoke = self.recorder(codes=(0, 1))
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 1)
        payload = self.status()
        self.assertEqual(len(calls), 2)
        self.assertEqual(payload['status'], 'failed')
        self.assertEqual([check['status'] for check in payload['checks']],
                         ['passed', 'failed', 'pending'])
        self.assertEqual(payload['checks'][1]['returncode'], 1)
        self.assertFalse((self.output / 'logs/inbound-xhttp-race.log').exists())

    def test_subprocess_env_is_readonly_for_every_check(self):
        calls, invoke = self.recorder()
        with patch.dict(os.environ, {'GOFLAGS': '-mod=mod', 'GOWORK': '/tmp/foreign.work',
                                     'MIHOMO_SOAK_SECONDS': '1800', 'MIHOMO_SOAK_WORKERS': '999'}), \
                patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output, soak_seconds=5), 0)
        self.assertEqual(len(calls), 6)
        for _, kwargs in calls:
            self.assertEqual(kwargs['env']['GOFLAGS'], '-mod=readonly')
            self.assertEqual(kwargs['env']['GOWORK'], 'off')
        self.assertEqual(calls[-1][1]['env']['MIHOMO_SOAK_SECONDS'], '5')
        self.assertEqual(calls[-1][1]['env']['MIHOMO_SOAK_WORKERS'], '128')
        self.assertNotIn('MIHOMO_SOAK_SECONDS', calls[0][1]['env'])

    def test_soak_command_uses_requested_budget(self):
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output, soak_seconds=5, workers=100), 0)
        argv, kwargs = calls[-1]
        self.assertEqual(argv, ['go', 'test', '-race', '-tags', 'with_gvisor',
                                '-run', '^TestSoakMixedSessionsUnderFaults$', '-count=1',
                                '-timeout', '125s', './transport/muxcool/'])
        self.assertEqual(calls[-2][0], ['go', 'test', '-tags', 'with_gvisor', '-list',
                                        '^TestSoakMixedSessionsUnderFaults$', './transport/muxcool/'])
        self.assertEqual(kwargs['timeout'], 125 + gate.GRACE_SECONDS)
        self.assertEqual(kwargs['env']['MIHOMO_SOAK_WORKERS'], '100')
        self.assertEqual(self.status()['checks'][-1]['name'], 'muxcool-soak')

    def test_preflight_missing_expected_test_fails_without_running_check(self):
        calls, invoke = self.recorder(listed='TestSomeOtherName\n')
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 1)
        payload = self.status()
        self.assertEqual(payload['status'], 'failed')
        self.assertEqual([check['status'] for check in payload['checks']],
                         ['passed', 'passed', 'failed'])
        self.assertIn('TestInboundVless_XHTTP', payload['checks'][2]['error'])
        self.assertEqual(len(calls), 3)
        self.assertFalse((self.output / 'logs/inbound-xhttp-race.log').exists())
        self.assertEqual((self.output / payload['checks'][2]['preflight_log']).read_text(),
                         'TestSomeOtherName\n')

    def test_missing_soak_test_cannot_report_success(self):
        calls, invoke = self.recorder(listed='TestInboundVless_XHTTP\n')
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output, soak_seconds=5), 1)
        payload = self.status()
        self.assertEqual(payload['status'], 'failed')
        self.assertIn('TestSoakMixedSessionsUnderFaults', payload['checks'][-1]['error'])
        self.assertEqual(len(self.run_calls(calls)), 3)

    def test_final_fingerprint_failure_cannot_report_success(self):
        calls, invoke = self.recorder()
        with patch.object(gate, 'source_fingerprint',
                          side_effect=[dict(FINGERPRINT), SystemExit('source unavailable')]), \
                patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 1)
        self.assertEqual(self.status()['status'], 'failed')
        self.assertIsNone(self.status()['fingerprint_after'])
        self.assertEqual(self.status()['error'], 'source unavailable')

    def test_invalid_soak_and_workers_never_create_output(self):
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            for soak_seconds, workers in ((1, 128), (4, 128), (-1, 128), (0, 99), (0, -1)):
                with self.subTest(soak_seconds=soak_seconds, workers=workers):
                    with self.assertRaises(SystemExit):
                        gate.run(self.target, self.output, soak_seconds=soak_seconds, workers=workers)
                    self.assertFalse(self.output.exists())
        self.assertEqual(calls, [])

    def test_missing_prepared_target_rejected_before_output(self):
        calls, invoke = self.recorder()
        missing = self.root / 'missing'
        incomplete = self.root / 'incomplete'
        incomplete.mkdir()
        with patch.object(gate, 'run_subprocess', invoke):
            for target in (missing, incomplete):
                with self.subTest(target=target):
                    with self.assertRaises(SystemExit):
                        gate.run(target, self.output)
                    self.assertFalse(self.output.exists())
        self.assertEqual(calls, [])

    def test_existing_output_is_refused_untouched(self):
        self.output.mkdir()
        marker = self.output / 'keep.txt'
        marker.write_text('keep\n')
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            with self.assertRaises(SystemExit):
                gate.run(self.target, self.output)
        self.assertEqual(marker.read_text(), 'keep\n')
        self.assertEqual(sorted(path.name for path in self.output.iterdir()), ['keep.txt'])
        self.assertEqual(calls, [])

    def test_dangling_symlink_output_is_refused_before_resolution(self):
        missing = self.root / 'not-created'
        self.output.symlink_to(missing)
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            with self.assertRaises(SystemExit):
                gate.run(self.target, self.output)
        self.assertFalse(missing.exists())
        self.assertEqual(calls, [])

    def test_subprocess_timeout_fails_run_and_stops_later_checks(self):
        calls, invoke = self.recorder(
            error_at=1, error=subprocess.TimeoutExpired(cmd='go test', timeout=630))
        with patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 1)
        payload = self.status()
        self.assertEqual(len(calls), 1)
        self.assertEqual(payload['status'], 'failed')
        self.assertEqual(payload['checks'][0]['status'], 'timeout')
        self.assertEqual(payload['checks'][0]['error'], 'timeout after 630s')
        self.assertEqual(payload['checks'][1]['status'], 'pending')

    def test_subprocess_exception_leaves_failed_status(self):
        calls, invoke = self.recorder(error_at=1, error=RuntimeError('boom'))
        with patch.object(gate, 'run_subprocess', invoke):
            with self.assertRaises(RuntimeError):
                gate.run(self.target, self.output)
        payload = self.status()
        self.assertEqual(payload['status'], 'failed')
        self.assertEqual(payload['error'], 'RuntimeError: boom')
        self.assertEqual(payload['checks'][0]['status'], 'failed')
        self.assertEqual(payload['checks'][0]['error'], 'RuntimeError: boom')
        self.assertIsNotNone(payload['completed_utc'])
        self.assertEqual(len(calls), 1)

    def test_success_is_not_published_before_final_fingerprint(self):
        calls, invoke = self.recorder()
        with patch.object(gate, 'run_subprocess', invoke):
            original = gate.after_fingerprint
            def inspect(target, payload):
                self.assertEqual(self.status()['status'], 'incomplete')
                return original(target, payload)
            with patch.object(gate, 'after_fingerprint', inspect):
                self.assertEqual(gate.run(self.target, self.output), 0)
        self.assertEqual(self.status()['status'], 'passed')

    def test_source_change_during_checks_fails_passing_run(self):
        before = dict(FINGERPRINT)
        after = dict(FINGERPRINT, sha256='c' * 64)
        calls, invoke = self.recorder()
        with patch.object(gate, 'source_fingerprint', side_effect=[before, after]), \
                patch.object(gate, 'run_subprocess', invoke):
            self.assertEqual(gate.run(self.target, self.output), 1)
        payload = self.status()
        self.assertEqual(payload['status'], 'failed')
        self.assertEqual(payload['error'], 'engine sources changed during checks')
        self.assertEqual(payload['fingerprint'], before)
        self.assertEqual(payload['fingerprint_after'], after)

    def test_source_fingerprint_binds_untracked_transport_and_nested_sources(self):
        repo = self.root / 'repo'
        repo.mkdir()
        (repo / 'go.mod').write_text('module engine\n')
        subprocess.run(['git', '-C', str(repo), 'init', '-q'], check=True, capture_output=True)
        subprocess.run(['git', '-C', str(repo), 'add', 'go.mod'], check=True, capture_output=True)
        subprocess.run(['git', '-C', str(repo), '-c', 'user.name=gate', '-c', 'user.email=gate@example',
                        'commit', '-q', '-m', 'base'], check=True, capture_output=True)
        transport = repo / 'transport/xhttp'
        transport.mkdir(parents=True)
        (transport / 'client.go').write_text('package xhttp\n')
        smux = repo / 'third_party/smux'
        smux.mkdir(parents=True)
        (smux / 'go.mod').write_text('module smux\n')
        (smux / 'go.sum').write_text('\n')
        session = smux / 'session.go'
        session.write_text('package smux\n')
        before = self.real_source_fingerprint(repo)
        session.write_text('package smux\n// mutated\n')
        after = self.real_source_fingerprint(repo)
        self.assertEqual(before['file_count'], 5)
        self.assertEqual(after['file_count'], 5)
        self.assertEqual(before['git_head'], after['git_head'])
        self.assertNotEqual(before['sha256'], after['sha256'])

    def test_fingerprint_scope_is_engine_sources_only(self):
        for name in ('transport/xhttp/client.go', 'transport/xdrive/wal.go',
                     'transport/muxcool/soak_test.go', 'transport/tlsmirror/record.go',
                     'third_party/smux/session.go', 'third_party/smux/go.mod',
                     'third_party/smux/go.sum', 'listener/inbound/vless_test.go',
                     'common/net/bufconn.go', 'common/net/deadline/deadline.go',
                     'go.mod', 'go.sum', 'transport/xhttp/sub/root.go'):
            self.assertTrue(gate.fingerprint_path(name), name)
        for name in ('config/config.go', 'adapter/outbound/base.go', 'main.go', 'go.work',
                     'listener/inbound/README.md', 'component/dialer/dialer.go',
                     'transport/xhttp/README.md'):
            self.assertFalse(gate.fingerprint_path(name), name)


if __name__ == '__main__':
    unittest.main()
