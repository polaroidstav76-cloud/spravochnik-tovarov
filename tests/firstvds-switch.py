import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec=importlib.util.spec_from_file_location('switch_module',Path(__file__).parents[1]/'switch.py')
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)


class SwitchTests(unittest.TestCase):
    def test_site_database_and_cookies_are_preserved_and_backup_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as name:
            path=Path(name)/'foto26.env';backup=Path(name)/'before.private'
            original='DATABASE_URL=existing-photo-site-database\nAUTH_SECRET=existing-cookie-key\nSUPABASE_KEY=old-provider-key\n'
            path.write_text(original);path.chmod(0o640)
            values={'ANON_KEY':'new-public-key','SERVICE_ROLE_KEY':'new-server-key','SUPABASE_PUBLISHABLE_KEY':'new-publishable-key'}
            module.install_site_env(path,backup,values)
            self.assertEqual(backup.read_text(),original)
            self.assertIn('DATABASE_URL=existing-photo-site-database\n',path.read_text())
            self.assertIn('AUTH_SECRET=existing-cookie-key\n',path.read_text())
            self.assertIn('CLOUDSHOP_BACKEND=firstvds-20261228\n',path.read_text())
            self.assertIn('SUPABASE_KEY=new-server-key\n',path.read_text())
            self.assertEqual(path.stat().st_mode & 0o777,0o640)
            module.install_site_env(path,backup,values)
            self.assertEqual(backup.read_text(),original)

    def test_retry_after_public_marker_cannot_refresh_database(self):
        with tempfile.TemporaryDirectory() as name:
            root=Path(name);(root/'cutover-started.json').write_text('{}')
            imported=[]
            def modules(value):
                imported.append(value)
                if value not in ('source','runtime'):raise AssertionError('No export or restore is allowed after exposure')
                return object()
            with patch.object(module,'helpers'),patch.object(module.importlib,'import_module',side_effect=modules),patch.object(module,'activate') as activate:
                module.run(root,root/'project',root/'site.env',root)
                activate.assert_called_once()
            self.assertEqual(imported,['source','runtime'])

    def test_existing_local_site_flag_also_blocks_any_database_refresh(self):
        with tempfile.TemporaryDirectory() as name:
            root=Path(name);env=root/'site.env';env.write_text('CLOUDSHOP_BACKEND="firstvds-20261228"\n')
            with patch.object(module,'helpers'),patch.object(module.importlib,'import_module',return_value=object()),patch.object(module,'activate') as activate:
                with self.assertRaisesRegex(RuntimeError,'replacement is forbidden'):
                    module.run(root,root/'project',env,root)
                activate.assert_not_called()


if __name__=='__main__':unittest.main()
