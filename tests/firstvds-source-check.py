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
            if args[1] == 'cp' and not args[2].endswith('.crt'):
                path = Path(args[2])
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                self.assertIn('Example\\:Test\\\\Password', path.read_text())
            if 'psql' in args:
                self.assertIn('PGSSLMODE=verify-full', args)
                position = args.index('psql')
                self.assertEqual(args[position-3:position], ['env', '-u', 'PGPASSWORD'])
                self.assertTrue(any(x.startswith('PGSSLROOTCERT=/tmp/cloudshop-source-') and x.endswith('.crt') for x in args))
                self.assertIn('-w', args)
                self.assertIn(module.USER, args)
                return subprocess.CompletedProcess(args, 0 if success else 1,
                    'SOURCE_OK|postgres|10\n' if success else '', 'authentication failed' if not success else '')
            return subprocess.CompletedProcess(args, 0, '', '')

        with patch.object(module, 'command', side_effect=fake), patch.object(module.getpass, 'getpass', return_value=password), patch.object(module, 'ensure_ca', return_value=directory / 'supabase-root.crt'):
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

    def test_invalid_ca_download_is_rejected(self):
        class InvalidDownload:
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def geturl(self): return module.CA_URL
            def read(self, size): return b'<html>not a certificate</html>'
        with tempfile.TemporaryDirectory() as name:
            directory = Path(name)
            with patch.object(module.urllib.request, 'urlopen', return_value=InvalidDownload()):
                with self.assertRaisesRegex(RuntimeError, 'Invalid certificate download'):
                    module.ensure_ca(directory)
            self.assertFalse((directory / 'supabase-root.crt').exists())

    def test_ca_failure_never_prompts_for_password(self):
        with tempfile.TemporaryDirectory() as name:
            result = subprocess.CompletedProcess([], 0, 'container-id', '')
            with patch.object(module, 'command', return_value=result), patch.object(module, 'ensure_ca', side_effect=RuntimeError('CA unavailable')), patch.object(module.getpass, 'getpass') as prompt:
                with self.assertRaisesRegex(RuntimeError, 'CA unavailable'):
                    module.check(Path(name) / 'credentials', Path('/test-stack'))
                prompt.assert_not_called()


if __name__ == '__main__':
    unittest.main()
