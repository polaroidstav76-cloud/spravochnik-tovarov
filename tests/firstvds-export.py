import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
spec = importlib.util.spec_from_file_location('exporter', Path(__file__).parents[1] / 'export.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ExportTests(unittest.TestCase):
    def fixture(self, path):
        value = module.Exporter(path, path / 'stack', module.DUMP_TEMPLATES)
        value.container = 'destination-client-container'
        value.folder.mkdir()
        return value

    def test_source_environment_overrides_destination_and_verifies_tls(self):
        with tempfile.TemporaryDirectory() as name:
            value = self.fixture(Path(name))
            args = value.client(['pg_dump', '-Fc'])
            self.assertIn('PGSSLMODE=verify-full', args)
            self.assertIn('PGHOST=' + module.source.HOST, args)
            self.assertIn('PGOPTIONS=-c default_transaction_read_only=on -c statement_timeout=0', args)
            self.assertEqual(args[-5:], ['env', '-u', 'PGPASSWORD', 'pg_dump', '-Fc'])

    def test_snapshot_is_held_and_rolled_back(self):
        with tempfile.TemporaryDirectory() as name:
            value = self.fixture(Path(name))
            # A real pipe process reproduces psql's interactive snapshot lifecycle.
            child = "import sys; sys.stdin.readline(); sys.stdin.readline(); print('00000001-00000002-1',flush=True); sys.stdin.readline(); sys.stdin.readline()"
            with patch.object(value, 'client', return_value=[sys.executable, '-u', '-c', child]):
                with value.hold_snapshot():
                    self.assertEqual(value.snapshot, '00000001-00000002-1')

    def test_failed_dump_is_not_published_as_complete(self):
        with tempfile.TemporaryDirectory() as name:
            value = self.fixture(Path(name))
            def failing(args, stdout, stderr, timeout):
                stdout.write(b'incomplete dump')
                stderr.write(b'private internal details')
                return subprocess.CompletedProcess(args, 1)
            with patch.object(module.subprocess, 'run', side_effect=failing):
                with self.assertRaisesRegex(RuntimeError, 'Export failed at data.sql'):
                    value.write('data.sql', ['pg_dump', '--data-only'])
            self.assertFalse((value.folder / 'data.sql').exists())
            self.assertFalse((value.folder / 'manifest.json').exists())
            self.assertFalse((Path(name) / 'latest-export.txt').exists())

    def test_official_dump_templates_are_valid_shell_and_keep_password_out(self):
        with tempfile.TemporaryDirectory() as name:
            value = self.fixture(Path(name))
            value.snapshot = '00000001-00000002-1'
            captured = []
            with patch.object(value, 'copy', return_value='/tmp/client.sh'), patch.object(value, 'write', side_effect=lambda *args: captured.append(args)):
                for kind in ('dumpSchemaScript','dumpDataScript','dumpRoleScript'):
                    value.shell_dump(kind + '.sql', kind, '--snapshot=' + value.snapshot)
                    script = value.folder / (kind + '.sql.client.sh')
                    self.assertNotIn('export PGPASSWORD=', script.read_text())
                    subprocess.run(['bash','-n',str(script)],check=True)
            self.assertEqual(len(captured), 3)
            self.assertTrue(any('EXCLUDED_SCHEMAS=' in arg and 'cron|net' in arg for arg in captured[1][1]))


if __name__ == '__main__':
    unittest.main()
