import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).parents[1]))
spec=importlib.util.spec_from_file_location('restore_module',Path(__file__).parents[1]/'restore.py')
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class RestoreTests(unittest.TestCase):
    def test_only_random_restrict_tokens_are_ignored_for_staging_refresh(self):
        with tempfile.TemporaryDirectory() as name:
            a,b=Path(name)/'a.sql',Path(name)/'b.sql'
            a.write_text('-- \\restrict random-one\nCREATE TABLE example(id int);\n-- \\unrestrict random-one\n')
            b.write_text('-- \\restrict random-two\nCREATE TABLE example(id int);\n-- \\unrestrict random-two\n')
            self.assertEqual(module.stable_dump_hash(a),module.stable_dump_hash(b))
            b.write_text('CREATE TABLE example(id text);\n')
            self.assertNotEqual(module.stable_dump_hash(a),module.stable_dump_hash(b))

    def test_public_switch_marker_blocks_staging_replacement(self):
        with tempfile.TemporaryDirectory() as name:
            root=Path(name);(root/'cutover-started.json').write_text('{}')
            value=module.Restore(root,root/'stack',True)
            found=subprocess.CompletedProcess([],0,'container-id','')
            with patch.object(module,'verify_export',return_value=(root/'export',{})),patch.object(module.source,'command',return_value=found),patch.object(value,'query',return_value={'tables':71,'users':13,'objects':160,'secrets':6}):
                with self.assertRaisesRegex(RuntimeError,'potentially live data'):
                    value.run()

    def test_copy_schema_mismatch_stops_before_writing(self):
        with tempfile.TemporaryDirectory() as name:
            data=Path(name)/'data.sql'
            data.write_text('COPY "auth"."users" ("id", "new_column") FROM stdin;\n')
            with self.assertRaisesRegex(RuntimeError,'auth.users.new_column'):
                module.check_copy_compatibility(data,[{'schema_name':'auth','table_name':'users','column_name':'id'}])

    def test_nonempty_destination_is_never_overwritten(self):
        value=module.Restore(Path('/protected'),Path('/stack'))
        result=subprocess.CompletedProcess([],0,'container-id','')
        with patch.object(module,'verify_export',return_value=(Path('/export'),{})),patch.object(module.source,'command',return_value=result),patch.object(value,'query',return_value={'tables':1,'users':0,'objects':0,'secrets':0}):
            with self.assertRaisesRegex(RuntimeError,'Target is not empty'):
                value.run()

    def test_vault_map_policies_counts_and_atomic_rollback_in_postgres(self):
        with tempfile.TemporaryDirectory() as name:
            directory=Path(name)
            (directory/'custom-auth-storage.json').write_text(json.dumps({'policies':[{'schemaname':'storage','tablename':'objects','policyname':'staff_read','roles':['authenticated','public'],'permissive':'PERMISSIVE','cmd':'SELECT','qual':'true','with_check':None}],'triggers':[]}))
            (directory/'vault-secrets-private.json').write_text(json.dumps([{'id':'11111111-1111-1111-1111-111111111111','name':'example','description':None,'decrypted_secret':"Fixture'Value\\Only"}]))
            counts=[{'schema_name':'public','table_name':'products','row_count':2},{'schema_name':'memories_private','table_name':'disk','row_count':1}]
            (directory/'table-counts.json').write_text(json.dumps(counts))
            good,number=module.supplemental_sql(directory)
            self.assertEqual(number,2)
            counts[0]['row_count']=3
            (directory/'table-counts.json').write_text(json.dumps(counts))
            bad,_=module.supplemental_sql(directory)
            payload=directory/'test-payload.json'
            payload.write_text(json.dumps({'good':good,'bad':bad}))
            node=r'''
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {PGlite} from '/tmp/iprint-test-tools/node_modules/@electric-sql/pglite/dist/index.js';
const p=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
async function fixture(){const db=new PGlite();await db.exec(`
CREATE ROLE authenticated;
CREATE SCHEMA memories_private; CREATE SCHEMA storage; CREATE SCHEMA vault; CREATE SCHEMA cron; CREATE SCHEMA net;
CREATE TABLE public.products(id integer); INSERT INTO products VALUES(1),(2);
CREATE TABLE storage.objects(id integer); ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
CREATE TABLE memories_private.disk(id boolean,secret_id uuid); INSERT INTO memories_private.disk VALUES(true,'11111111-1111-1111-1111-111111111111');
CREATE TABLE vault.secrets(id uuid PRIMARY KEY,name text,secret text);
CREATE FUNCTION vault.create_secret(text,text,text) RETURNS uuid LANGUAGE sql AS $$ INSERT INTO vault.secrets VALUES('22222222-2222-2222-2222-222222222222',$2,$1) RETURNING id $$;
CREATE TABLE cron.job(id integer); CREATE TABLE net.http_request_queue(id integer);
`);return db;}
const success=await fixture();await success.exec('BEGIN;'+p.good+'COMMIT;');
assert.equal((await success.query('SELECT secret_id::text AS id FROM memories_private.disk')).rows[0].id,'22222222-2222-2222-2222-222222222222');
assert.equal((await success.query("SELECT count(*)::int AS n FROM pg_policies WHERE policyname='staff_read'")).rows[0].n,1);
await success.close();
const failure=await fixture();let rejected=false;try{await failure.exec('BEGIN;'+p.bad+'COMMIT;');}catch(e){rejected=/ROW_COUNT_MISMATCH/.test(e.message);await failure.exec('ROLLBACK;');}
assert.ok(rejected);assert.equal((await failure.query('SELECT count(*)::int AS n FROM vault.secrets')).rows[0].n,0);
assert.equal((await failure.query("SELECT count(*)::int AS n FROM pg_policies WHERE policyname='staff_read'")).rows[0].n,0);
assert.equal((await failure.query('SELECT secret_id::text AS id FROM memories_private.disk')).rows[0].id,'11111111-1111-1111-1111-111111111111');
await failure.close();console.log('PASS actual PostgreSQL: Vault map, policies, row counts, failed-check rollback');
'''
            program=directory/'test.mjs';program.write_text(node)
            subprocess.run(['node',str(program),str(payload)],check=True)


if __name__=='__main__':
    unittest.main()
