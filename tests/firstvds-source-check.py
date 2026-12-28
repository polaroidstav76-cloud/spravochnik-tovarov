import importlib.util
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('source_check', Path(__file__).parents[1] / 'source.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SourceCheck(unittest.TestCase):
    def exercise(self, directory, success=True):
        calls = []
        password = 'Example:Test\\Password-OnlyForUnitTests'

        def fake(args):
            calls.append(args)
            self.assertNotIn(password, ' '.join(args))
            if args[1] == 'compose':
                return subprocess.CompletedProcess(args, 0, 'container-id\n', '')
            if args[1] == 'cp':
                path = Path(args[2])
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                self.assertIn('Example\\:Test\\\\Password', path.read_text())
            if 'psql' in args:
                self.assertIn('PGSSLMODE=verify-full', args)
                self.assertIn('-w', args)
                self.assertIn(module.USER, args)
                return subprocess.CompletedProcess(args, 0 if success else 1,
                    'SOURCE_OK|postgres|10\n' if success else '', 'authentication failed' if not success else '')
            return subprocess.CompletedProcess(args, 0, '', '')

        with patch.object(module, 'command', side_effect=fake), patch.object(module.getpass, 'getpass', return_value=password):
            if success:
                module.check(directory, Path('/test-stack'))
            else:
                with self.assertRaisesRegex(RuntimeError, 'authentication failed'):
                    module.check(directory, Path('/test-stack'))
        self.assertIn('rm', calls[-1])
        self.assertTrue(calls[-1][-1].startswith('/tmp/cloudshop-source-'))
        self.assertEqual(list(directory.glob('.pending-*')), [])
        self.assertEqual((directory / 'source.pgpass').exists(), success)

    def test_password_escaping_and_hidden_arguments(self):
        with tempfile.TemporaryDirectory() as name:
            self.exercise(Path(name) / 'credentials')

    def test_failed_auth_cleans_temporary_files(self):
        with tempfile.TemporaryDirectory() as name:
            self.exercise(Path(name) / 'credentials', False)


if __name__ == '__main__':
    unittest.main()
