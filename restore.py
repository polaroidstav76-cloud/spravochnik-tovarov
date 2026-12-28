#!/usr/bin/env python3
"""Restore a verified export into the isolated empty Docker database only.

No production endpoint changes, no cron jobs activated, no storage objects downloaded.
Import, Vault re-encryption and row-count checks share one transaction.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import textwrap

import source

SKIP = {
    ('auth','schema_migrations'), ('storage','migrations'),
    ('storage','buckets_vectors'), ('storage','vector_indexes'),
    ('storage','buckets_analytics'),
}
REQUIRED = {'roles.sql','schema.sql','data.sql','table-counts.json',
    'vault-secrets-private.json','extensions.json','custom-auth-storage.json'}
COPY = re.compile(r'^COPY "((?:[^"]|"")+)"\."((?:[^"]|"")+)" \((.*)\) FROM stdin;$')
IDENT = re.compile(r'"((?:[^"]|"")+)"')


def identifier(value):
    return '"' + value.replace('"','""') + '"'


def literal(value):
    if value is None:
        return 'NULL'
    return "'" + str(value).replace("'", "''") + "'"


def stable_dump_hash(path):
    # PostgreSQL randomizes psql restrict tokens. Those commented client guards are
    # not schema or role changes; all actual SQL remains in the comparison.
    lines=path.read_bytes().splitlines(keepends=True)
    return hashlib.sha256(b''.join(line for line in lines if not re.match(rb'^-- \\(?:un)?restrict ',line))).hexdigest()


def verify_export(root):
    folder = Path((root / 'latest-export.txt').read_text().strip())
    if folder.is_symlink() or folder.resolve().parent != root.resolve():
        raise RuntimeError('Export is outside the protected migration directory.')
    manifest = json.loads((folder / 'manifest.json').read_text())
    if manifest.get('status') != 'export_complete' or manifest.get('source_project') != 'tmxluzvymwldtxbaiekn':
        raise RuntimeError('Wrong or incomplete export manifest.')
    names = set()
    for entry in manifest['artifacts']:
        name = entry['name']
        if Path(name).name != name or name in names:
            raise RuntimeError('Unsafe or duplicate export artifact name.')
        names.add(name)
        path = folder / name
        if path.is_symlink() or path.stat().st_uid != os.geteuid():
            raise RuntimeError('Unsafe export artifact.')
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(block)
        if path.stat().st_size != entry['bytes'] or digest.hexdigest() != entry['sha256']:
            raise RuntimeError('Export checksum mismatch: ' + name)
    if not REQUIRED.issubset(names):
        raise RuntimeError('Required export files are missing.')
    return folder, manifest


def check_copy_compatibility(data, columns):
    known = {(r['schema_name'],r['table_name'],r['column_name']) for r in columns}
    with data.open() as stream:
        for line in stream:
            match = COPY.fullmatch(line.rstrip('\n'))
            if not match:
                continue
            schema, table = [x.replace('""','"') for x in match.group(1,2)]
            if schema not in ('auth','storage'):
                continue
            for value in IDENT.findall(match.group(3)):
                column = value.replace('""','"')
                if (schema,table,column) not in known:
                    raise RuntimeError('Target service schema is incompatible: ' + schema + '.' + table + '.' + column)


def supplemental_sql(folder):
    custom = json.loads((folder / 'custom-auth-storage.json').read_text())
    result = ['SET standard_conforming_strings=on;']
    for policy in custom.get('policies') or []:
        if policy['schemaname'] not in ('auth','storage'):
            raise RuntimeError('Unexpected policy schema.')
        if policy['cmd'] not in ('ALL','SELECT','INSERT','UPDATE','DELETE'):
            raise RuntimeError('Unexpected policy command.')
        if policy['permissive'] not in ('PERMISSIVE','RESTRICTIVE'):
            raise RuntimeError('Unexpected policy mode.')
        table = identifier(policy['schemaname']) + '.' + identifier(policy['tablename'])
        name = identifier(policy['policyname'])
        roles = ','.join('PUBLIC' if x == 'public' else identifier(x) for x in policy['roles'])
        if not roles:
            raise RuntimeError('Policy has no roles.')
        result.append(f'DROP POLICY IF EXISTS {name} ON {table};')
        sql = f'CREATE POLICY {name} ON {table} AS {policy["permissive"]} FOR {policy["cmd"]} TO {roles}'
        if policy.get('qual'):
            sql += ' USING (' + policy['qual'] + ')'
        if policy.get('with_check'):
            sql += ' WITH CHECK (' + policy['with_check'] + ')'
        result.append(sql + ';')
    for trigger in custom.get('triggers') or []:
        definition = trigger['definition']
        # Service-owned trigger functions are created by service migrations.
        if not re.search(r'EXECUTE (?:FUNCTION|PROCEDURE) (?:"?public"?|"?[a-z_]+_private"?)\.', definition):
            continue
        if trigger['schema_name'] not in ('auth','storage'):
            raise RuntimeError('Unexpected trigger schema.')
        table = identifier(trigger['schema_name']) + '.' + identifier(trigger['table_name'])
        result.append('DROP TRIGGER IF EXISTS ' + identifier(trigger['tgname']) + ' ON ' + table + ';')
        result.append(definition.rstrip(';') + ';')
    # Vault ciphertext cannot be copied between installations. Re-encrypt through its API,
    # keeping a map for the known UUID reference in the memories disk configuration.
    result += ['CREATE TEMP TABLE migration_secret_map(old_id uuid PRIMARY KEY,new_id uuid NOT NULL) ON COMMIT DROP;']
    vault = json.loads((folder / 'vault-secrets-private.json').read_text())
    for record in vault:
        result.append('INSERT INTO migration_secret_map SELECT ' + literal(record['id']) + '::uuid, vault.create_secret(' +
            ','.join(literal(record.get(key)) for key in ('decrypted_secret','name','description')) + ');')
    result.append("DO $map$ BEGIN IF to_regclass('memories_private.disk') IS NOT NULL THEN UPDATE memories_private.disk d SET secret_id=m.new_id FROM migration_secret_map m WHERE d.secret_id=m.old_id; END IF; END $map$;")
    counts = [r for r in json.loads((folder / 'table-counts.json').read_text()) if (r['schema_name'],r['table_name']) not in SKIP]
    result.append('CREATE TEMP TABLE migration_expected_rows(schema_name text,table_name text,row_count bigint) ON COMMIT DROP;')
    for record in counts:
        result.append('INSERT INTO migration_expected_rows VALUES (' + literal(record['schema_name']) + ',' +
            literal(record['table_name']) + ',' + str(int(record['row_count'])) + ');')
    result.append("""DO $verify$
DECLARE r record; actual bigint;
BEGIN
 FOR r IN SELECT * FROM migration_expected_rows LOOP
  EXECUTE format('SELECT count(*) FROM %I.%I',r.schema_name,r.table_name) INTO actual;
  IF actual <> r.row_count THEN RAISE EXCEPTION 'ROW_COUNT_MISMATCH %.%',r.schema_name,r.table_name; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM cron.job) THEN RAISE EXCEPTION 'CRON_MUST_REMAIN_EMPTY'; END IF;
 IF EXISTS(SELECT 1 FROM net.http_request_queue) THEN RAISE EXCEPTION 'OUTBOUND_QUEUE_MUST_REMAIN_EMPTY'; END IF;
 IF EXISTS(SELECT 1 FROM memories_private.disk d LEFT JOIN vault.secrets s ON s.id=d.secret_id WHERE d.secret_id IS NOT NULL AND s.id IS NULL) THEN RAISE EXCEPTION 'VAULT_REFERENCE_MISSING'; END IF;
END $verify$;""")
    return '\n'.join(result) + '\n', len(counts)


class Restore:
    def __init__(self, root, project, refresh_staging=False):
        self.root, self.project = root, project
        self.refresh_staging=refresh_staging
        self.container = ''
        self.remote = '/tmp/cloudshop-restore-' + secrets.token_hex(12) + '.sql'
        self.folder = None

    def client(self, args):
        # This is deliberately the local destination connection, never the source.
        return ['docker','exec','--user','root',self.container] + args

    def psql(self, args):
        return self.client(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-h','127.0.0.1','-U','postgres','-d','postgres'] + args)

    def query(self, sql):
        result = source.command(self.psql(['-c',sql]))
        if result.returncode:
            raise RuntimeError('Destination preflight query failed. No source changes made.')
        return json.loads(result.stdout)

    def run(self):
        os.umask(0o077)
        folder, manifest = verify_export(self.root)
        info = source.command(['docker','compose','--project-directory',str(self.project),'ps','-q','db'])
        self.container = info.stdout.strip()
        if info.returncode or not self.container or '\n' in self.container:
            raise RuntimeError('Destination container not found.')
        empty = self.query("SELECT json_build_object('tables',(SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind IN ('r','p') AND (n.nspname='public' OR right(n.nspname,8)='_private')),'users',(SELECT count(*) FROM auth.users),'objects',(SELECT count(*) FROM storage.objects),'secrets',(SELECT count(*) FROM vault.secrets))")
        if self.refresh_staging:
            if (self.root/'cutover-started.json').exists() or (self.root/'cutover-complete.json').exists():
                raise RuntimeError('A public switch has started. Refusing to replace any potentially live data.')
            site_env=Path('/etc/foto26.env')
            if site_env.exists() and re.search(r'^CLOUDSHOP_BACKEND=[\"\x27]?firstvds-20261228',site_env.read_text(),re.M):
                raise RuntimeError('Local backend may already be public. Staging refresh refused.')
            ready=json.loads((self.root/'runtime-ready.json').read_text())
            if ready.get('status')!='runtime_ready' or ready.get('production_switched'):
                raise RuntimeError('Only a confirmed isolated staging restore can be refreshed.')
            previous=Path(ready['restore'])
            if previous.is_symlink() or previous.resolve().parent!=self.root.resolve():
                raise RuntimeError('Unexpected previous staging restore.')
            old=Path(json.loads((previous/'result.json').read_text())['source_export'])
            if old.resolve().parent!=self.root.resolve():
                raise RuntimeError('Unexpected previous source export.')
            for name in ('roles.sql','schema.sql'):
                if stable_dump_hash(old/name)!=stable_dump_hash(folder/name):
                    raise RuntimeError('Source schema or roles changed. A fresh isolated restore is required.')
        elif any(empty.values()):
            raise RuntimeError('Target is not empty. Refusing to overwrite or duplicate data.')
        columns = self.query("SELECT json_agg(r) FROM (SELECT table_schema AS schema_name,table_name,column_name FROM information_schema.columns WHERE table_schema IN ('auth','storage')) r")
        check_copy_compatibility(folder / 'data.sql', columns)
        available = self.query('SELECT json_agg(name) FROM pg_available_extensions')
        for extension in json.loads((folder / 'extensions.json').read_text()):
            if extension['extname'] not in available:
                raise RuntimeError('Missing target extension: ' + extension['extname'])
        supplemental, number = supplemental_sql(folder)
        self.folder = self.root / ('restore-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + secrets.token_hex(3))
        self.folder.mkdir(mode=0o700)
        print('Checking export: OK. Destination staging guard and service schemas: OK.',flush=True)
        with (self.folder / 'destination-before-restore.dump').open('wb') as out, (self.folder / 'backup-private.log').open('wb') as err:
            result = subprocess.run(self.client(['pg_dump','-h','127.0.0.1','-U','postgres','-d','postgres','-Fc']),stdout=out,stderr=err,timeout=180)
        if result.returncode:
            raise RuntimeError('Cannot back up the empty target. Import not started.')
        script = self.folder / 'restore-private.sql'
        with script.open('wb') as out:
            if self.refresh_staging:
                tables=self.query("SELECT json_agg(r) FROM (SELECT n.nspname AS schema_name,c.relname AS table_name FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind IN ('r','p') AND NOT c.relispartition AND (n.nspname IN ('public','auth','storage') OR right(n.nspname,8)='_private')) r")
                targets=[identifier(r['schema_name'])+'.'+identifier(r['table_name']) for r in tables if (r['schema_name'],r['table_name']) not in SKIP]
                out.write(('SET session_replication_role=replica;\nTRUNCATE '+','.join(targets+['vault.secrets'])+' CASCADE;\n').encode())
                files=('data.sql',)
            else:
                out.write(b'ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON TABLES FROM anon,authenticated,service_role;\nALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon,authenticated,service_role;\nALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM anon,authenticated,service_role;\n')
                files=('roles.sql','schema.sql','data.sql')
            for name in files:
                with (folder / name).open('rb') as src:
                    shutil.copyfileobj(src,out)
                out.write(b'\n')
            out.write(supplemental.encode())
        try:
            if source.command(['docker','cp',str(script),self.container + ':' + self.remote]).returncode:
                raise RuntimeError('Cannot stage the protected import script.')
            print('Restoring and verifying row counts in one transaction. Please wait.',flush=True)
            with (self.folder / 'restore-private.log').open('wb') as log:
                result = subprocess.run(self.psql(['--single-transaction','-f',self.remote]),stdout=log,stderr=log,timeout=900)
            if result.returncode:
                raise RuntimeError('Import transaction failed; it was not committed. Private diagnostics saved in ' + str(self.folder) + '. Do not send the SQL/log contents to chat.')
            restored = {'status':'restore_complete','source_export':str(folder),'verified_table_counts':number,
                'created_utc':datetime.now(timezone.utc).isoformat(),'source_snapshot':manifest['snapshot'],
                'cron_enabled':False,'production_switched':False,'storage_file_contents_copied':False}
            (self.folder / 'result.json').write_text(json.dumps(restored,indent=2) + '\n')
            (self.root / 'latest-restore.txt').write_text(str(self.folder) + '\n')
            print('RESTORE_OK: ' + str(number) + ' table row counts matched the export.',flush=True)
            print('Vault re-encrypted; memories token reference remapped. Cron remains disabled. No production cutover.',flush=True)
        finally:
            source.command(self.client(['rm','-f',self.remote]))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--credentials-dir',type=Path,default=Path('/root/cloudshop-migration'))
    parser.add_argument('--project',type=Path,default=Path('/opt/cloudshop-supabase'))
    parser.add_argument('--refresh-staging',action='store_true')
    args = parser.parse_args()
    try:
        Restore(args.credentials_dir,args.project,args.refresh_staging).run()
    except Exception as error:
        print(textwrap.fill('STOP: ' + str(error),width=78),file=sys.stderr)
        sys.exit(1)
