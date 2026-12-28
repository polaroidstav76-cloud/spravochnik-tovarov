import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).parents[1]))
spec=importlib.util.spec_from_file_location('runtime_helper',Path(__file__).parents[1]/'runtime.py')
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)


class RuntimeTests(unittest.TestCase):
    def test_jwt_policy_matches_published_functions_and_is_idempotent(self):
        original="if (req.method !== 'OPTIONS' && VERIFY_JWT) { return; }"
        updated=module.jwt_router(original)
        self.assertIn('"staff-admin":true',updated)
        self.assertIn('"photo-links":false',updated)
        self.assertIn('?? true',updated)
        self.assertEqual(module.jwt_router(updated),updated)
        with self.assertRaises(RuntimeError):module.jwt_router('unexpected router')

    def test_email_password_login_enabled_without_public_registration_or_key_rotation(self):
        with tempfile.TemporaryDirectory() as name:
            path=Path(name)/'.env'
            path.write_text('ANON_KEY=fixture-public-key\nSERVICE_ROLE_KEY=fixture-private-key\nJWT_SECRET=fixture-signing-key\nENABLE_EMAIL_SIGNUP=false\nDISABLE_SIGNUP=true\n')
            module.update_env(path)
            values=module.env_values(path)
            self.assertEqual(values['ENABLE_EMAIL_SIGNUP'],'true')
            self.assertEqual(values['DISABLE_SIGNUP'],'true')
            self.assertEqual(values['JWT_SECRET'],'fixture-signing-key')
            self.assertEqual(values['SERVICE_ROLE_KEY'],'fixture-private-key')
            self.assertEqual(values['FUNCTIONS_VERIFY_JWT'],'true')

    def test_download_tampering_is_rejected(self):
        class Fake:
            def __enter__(self):return self
            def __exit__(self,*args):pass
            def read(self,limit):return b'changed code'
        with patch.object(module.urllib.request,'urlopen',return_value=Fake()):
            with self.assertRaisesRegex(RuntimeError,'checksum mismatch'):
                module.get_file('staff-admin')


if __name__=='__main__':unittest.main()
