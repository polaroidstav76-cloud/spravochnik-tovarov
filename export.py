#!/usr/bin/env python3
"""Read-only export to FirstVDS. Never restores data or changes application URLs.

Dump templates are derived from Supabase CLI, pinned below (MIT license).
The destination container supplies only PostgreSQL 17 client programs.
"""
import argparse
import contextlib
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import subprocess
import sys
import textwrap

import source

CLI_COMMIT = 'a0fa3a04920263ed15e4f2d903dd4b02fe5e9931'
CLI_LICENSE = 'MIT License\n\nCopyright (c) 2021 Supabase, Inc. and contributors\n\nPermission is hereby granted, free of charge, to any person obtaining a copy\nof this software and associated documentation files (the "Software"), to deal\nin the Software without restriction, including without limitation the rights\nto use, copy, modify, merge, publish, distribute, sublicense, and/or sell\ncopies of the Software, and to permit persons to whom the Software is\nfurnished to do so, subject to the following conditions:\n\nThe above copyright notice and this permission notice shall be included in all\ncopies or substantial portions of the Software.\n\nTHE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\nIMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\nFITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE\nAUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER\nLIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,\nOUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE\nSOFTWARE.\n'
DUMP_TEMPLATES = {'dumpSchemaScript': '#!/usr/bin/env bash\nset -euo pipefail\n\nexport PGHOST="$PGHOST"\nexport PGPORT="$PGPORT"\nexport PGUSER="$PGUSER"\nexport PGPASSWORD="$PGPASSWORD"\nexport PGDATABASE="$PGDATABASE"\n\n# Explanation of pg_dump flags:\n#\n#   --schema-only     omit data like migration history, pgsodium key, etc.\n#   --exclude-schema  omit internal schemas as they are maintained by platform\n#\n# Explanation of sed substitutions:\n#\n#   - do not emit psql meta commands\n#   - do not alter superuser role "supabase_admin"\n#   - do not alter foreign data wrappers owner\n#   - do not include ACL changes on internal schemas\n#   - do not include RLS policies on cron extension schema\n#   - do not include event triggers\n#   - do not create pgtle schema and extension comments\n#   - do not create publication "supabase_realtime"\n#   - do not set transaction_timeout which requires pg17\npg_dump \\\n    --schema-only \\\n    --quote-all-identifier \\\n    --role "postgres" \\\n    --exclude-schema "${EXCLUDED_SCHEMAS:-}" \\\n    ${EXTRA_FLAGS:-} \\\n| sed -E \'s/^\\\\(un)?restrict .*$/-- &/\' \\\n| sed -E \'s/^CREATE SCHEMA "/CREATE SCHEMA IF NOT EXISTS "/\' \\\n| sed -E \'s/^CREATE TABLE "/CREATE TABLE IF NOT EXISTS "/\' \\\n| sed -E \'s/^CREATE SEQUENCE "/CREATE SEQUENCE IF NOT EXISTS "/\' \\\n| sed -E \'s/^CREATE VIEW "/CREATE OR REPLACE VIEW "/\' \\\n| sed -E \'s/^CREATE FUNCTION "/CREATE OR REPLACE FUNCTION "/\' \\\n| sed -E \'s/^CREATE TRIGGER "/CREATE OR REPLACE TRIGGER "/\' \\\n| sed -E \'s/^CREATE PUBLICATION "supabase_realtime/-- &/\' \\\n| sed -E \'s/^CREATE EVENT TRIGGER /-- &/\' \\\n| sed -E \'s/^         WHEN TAG IN /-- &/\' \\\n| sed -E \'s/^   EXECUTE FUNCTION /-- &/\' \\\n| sed -E \'s/^ALTER EVENT TRIGGER /-- &/\' \\\n| sed -E \'s/^ALTER PUBLICATION "supabase_realtime_/-- &/\' \\\n| sed -E \'s/^ALTER FOREIGN DATA WRAPPER (.+) OWNER TO /-- &/\' \\\n| sed -E \'s/^ALTER DEFAULT PRIVILEGES FOR ROLE "supabase_admin"/-- &/\' \\\n| sed -E \'s/^GRANT ALL ON FOREIGN DATA WRAPPER (.+) TO "postgres" WITH GRANT OPTION/-- &/\' \\\n| LC_ALL=C sed -E "s/^GRANT (.+) ON [A-Z ]+ \\"(${EXCLUDED_SCHEMAS:-})\\"[. ]/-- &/" \\\n| LC_ALL=C sed -E "s/^REVOKE (.+) ON [A-Z ]+ \\"(${EXCLUDED_SCHEMAS:-})\\"[. ]/-- &/" \\\n| sed -E \'s/^(CREATE EXTENSION IF NOT EXISTS "pg_tle").+/\\1;/\' \\\n| sed -E \'s/^(CREATE EXTENSION IF NOT EXISTS "pgsodium").+/\\1;/\' \\\n| sed -E \'s/^(CREATE EXTENSION IF NOT EXISTS "pgmq").+/\\1;/\' \\\n| sed -E \'s/^COMMENT ON EXTENSION (.+)/-- &/\' \\\n| sed -E \'s/^CREATE POLICY "cron_job_/-- &/\' \\\n| sed -E \'s/^ALTER TABLE "cron"/-- &/\' \\\n| sed -E \'s/^SET transaction_timeout = 0;/-- &/\' \\\n| sed -E "${EXTRA_SED:-}"\n', 'dumpDataScript': '#!/usr/bin/env bash\nset -euo pipefail\n\nexport PGHOST="$PGHOST"\nexport PGPORT="$PGPORT"\nexport PGUSER="$PGUSER"\nexport PGPASSWORD="$PGPASSWORD"\nexport PGDATABASE="$PGDATABASE"\n\n# Disable triggers so that data dump can be restored exactly as it is\necho "SET session_replication_role = replica;\n"\n\n# Explanation of pg_dump flags:\n#\n#   --exclude-schema omit data from internal schemas as they are maintained by platform\n#   --exclude-table  omit data from platform migration history and tables postgres cannot restore\n#   --column-inserts only column insert syntax is supported, ie. no copy from stdin\n#   --schema \'*\'     include all other schemas by default\n#\n# Explanation of sed substitutions:\n#\n#   - do not emit psql meta commands\n#\n# Never delete SQL comments because multiline records may begin with them.\npg_dump \\\n    --data-only \\\n    --quote-all-identifier \\\n    --role "postgres" \\\n    --exclude-schema "${EXCLUDED_SCHEMAS:-}" \\\n    --exclude-table "auth.schema_migrations" \\\n    --exclude-table "storage.migrations" \\\n    --exclude-table "supabase_functions.migrations" \\\n    --exclude-table "storage.buckets_vectors" \\\n    --exclude-table "storage.vector_indexes" \\\n    --schema "$INCLUDED_SCHEMAS" \\\n    ${EXTRA_FLAGS:-} \\\n| sed -E \'s/^\\\\(un)?restrict .*$/-- &/\'\n\n# Reset session config generated by pg_dump\necho "RESET ALL;"\n', 'dumpRoleScript': '#!/usr/bin/env bash\nset -euo pipefail\n\nexport PGHOST="$PGHOST"\nexport PGPORT="$PGPORT"\nexport PGUSER="$PGUSER"\nexport PGPASSWORD="$PGPASSWORD"\nexport PGDATABASE="$PGDATABASE"\n\n# Explanation of pg_dumpall flags:\n#\n#   --roles-only     only include create, alter, and grant role statements\n#\n# Explanation of sed substitutions:\n#\n#   - do not emit psql meta commands\n#   - do not create or alter reserved roles as they are blocked by supautils\n#   - explicitly allow altering safe attributes, ie. statement_timeout, pgrst.*\n#   - discard role attributes that require superuser, ie. nosuperuser, noreplication\n#   - do not alter membership grants by supabase_admin role\n#   - do not grant parameter privileges to reserved roles outside quoted SQL\npg_dumpall \\\n    --roles-only \\\n    --role "postgres" \\\n    --quote-all-identifier \\\n    --no-role-passwords \\\n    --no-comments \\\n| LC_ALL=C awk -v reserved_roles="$RESERVED_ROLES" \'\n# Parenthesized field references survive the CLI dry-run expander.\nBEGIN { single_quote = sprintf("%c", 39) }\n{\n    line = $(0)\n    if (quote == "" && line ~ ("^GRANT [A-Z ,]+ ON PARAMETER \\".*\\" TO \\"(" reserved_roles ")\\"([ ;]|$)"))\n        $(0) = "-- " line\n    print\n    count = length(line)\n    end = 0\n    for (i = 1; i <= count; i++) {\n        if (i > end) {\n            chunk = substr(line, i, 1025)\n            start = i\n            end = i + 1023\n        }\n        char = substr(chunk, i - start + 1, 1)\n        next_char = substr(chunk, i - start + 2, 1)\n        if (quote != "") {\n            if (char == quote) {\n                if (next_char == quote) i++\n                else quote = ""\n            }\n        } else if (char == single_quote || char == "\\"") quote = char\n        else if (char == "-" && next_char == "-") break\n    }\n}\' \\\n| sed -E \'s/^\\\\(un)?restrict .*$/-- &/\' \\\n| sed -E "s/^CREATE ROLE \\"($RESERVED_ROLES)\\"/-- &/" \\\n| sed -E "s/^ALTER ROLE \\"($RESERVED_ROLES)\\"/-- &/" \\\n| sed -E "s/ (NOSUPERUSER|NOREPLICATION)//g" \\\n| sed -E "s/^-- (.* SET \\"($ALLOWED_CONFIGS)\\" .*)/\\1/" \\\n| sed -E "s/GRANT \\".*\\" TO \\"($RESERVED_ROLES)\\"/-- &/" \\\n| sed -E "${EXTRA_SED:-}" \\\n| uniq\n\n# Reset session config generated by pg_dump\necho "RESET ALL;"\n', 'MANAGED_SCHEMAS': ['information_schema', 'pg_*', '_analytics', '_realtime', '_supavisor', 'auth', 'etl', 'extensions', 'pgbouncer', 'realtime', 'storage', 'supabase_functions', 'supabase_migrations', 'cron', 'dbdev', 'graphql', 'graphql_public', 'net', 'pgmq', 'pgsodium', 'pgsodium_masks', 'pgtle', 'repack', 'tiger', 'tiger_data', 'timescaledb_*', '_timescaledb_*', 'topology', 'vault'], 'DATA_DUMP_EXCLUDED_SCHEMAS': ['information_schema', 'pg_*', 'graphql', 'graphql_public', 'pgsodium', 'pgsodium_masks', 'pgtle', 'repack', 'tiger', 'tiger_data', 'timescaledb_*', '_timescaledb_*', 'topology', 'vault', 'etl', 'extensions', 'pgbouncer', 'realtime', 'supabase_migrations', '_analytics', '_realtime', '_supavisor'], 'RESERVED_ROLES': ['anon', 'authenticated', 'authenticator', 'cli_login_.*', 'dashboard_user', 'pgbouncer', 'postgres', 'service_role', 'supabase_.*', 'pgsodium_keyholder', 'pgsodium_keyiduser', 'pgsodium_keymaker', 'pgtle_admin']}

SNAPSHOT = re.compile(r'^[0-9A-Fa-f]+-[0-9A-Fa-f]+-[0-9]+$')


class Exporter:
    def __init__(self, credentials, project, templates):
        self.credentials = credentials
        self.project = project
        self.templates = templates
        self.container = ''
        self.prefix = '/tmp/cloudshop-export-' + secrets.token_hex(12)
        self.remote_files = []
        self.snapshot = None
        self.folder = credentials / ('export-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + secrets.token_hex(3))

    def client(self, args):
        values = {
            'PGHOST': source.HOST, 'PGPORT': '5432', 'PGUSER': source.USER,
            'PGDATABASE': 'postgres', 'PGPASSFILE': self.prefix + '.pgpass',
            'PGSSLMODE': 'verify-full', 'PGSSLROOTCERT': self.prefix + '.crt',
            'PGCONNECT_TIMEOUT': '20',
            'PGOPTIONS': '-c default_transaction_read_only=on -c statement_timeout=0',
        }
        result = ['docker', 'exec', '-i', '--user', 'root']
        for key, value in values.items():
            result += ['-e', key + '=' + value]
        return result + [self.container, 'env', '-u', 'PGPASSWORD'] + args

    def copy(self, local, suffix):
        remote = self.prefix + suffix
        self.remote_files.append(remote)
        result = source.command(['docker', 'cp', str(local), self.container + ':' + remote])
        if result.returncode:
            raise RuntimeError('Cannot copy export client configuration. No import attempted.')
        return remote

    @contextlib.contextmanager
    def hold_snapshot(self):
        with (self.folder / 'snapshot-private.log').open('wb') as errors:
            process = subprocess.Popen(self.client(['psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1']),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors)
            try:
                process.stdin.write(b'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT pg_export_snapshot();\n')
                process.stdin.flush()
                if not select.select([process.stdout], [], [], 30)[0]:
                    raise RuntimeError('Source snapshot did not respond. Export stopped.')
                value = process.stdout.readline().decode().strip()
                if not SNAPSHOT.fullmatch(value):
                    raise RuntimeError('Cannot establish a consistent source snapshot. Export stopped.')
                self.snapshot = value
                yield
                if process.poll() is not None:
                    raise RuntimeError('Snapshot connection closed before export completed.')
            finally:
                if process.poll() is None:
                    try:
                        process.stdin.write(b'ROLLBACK;\n\\q\n')
                        process.stdin.flush()
                        process.wait(timeout=10)
                    except (OSError, subprocess.TimeoutExpired):
                        process.kill()
                        process.wait()
                process.stdin.close()
                process.stdout.close()

    def write(self, name, args, is_json=False):
        partial = self.folder / (name + '.partial')
        with partial.open('wb') as output, (self.folder / (name + '.private.log')).open('wb') as errors:
            result = subprocess.run(self.client(args), stdout=output, stderr=errors, timeout=600)
        if result.returncode:
            raise RuntimeError('Export failed at ' + name + '. Private diagnostic log retained; do not send its contents to chat.')
        if not partial.stat().st_size:
            raise RuntimeError('Empty export artifact: ' + name)
        if is_json:
            json.loads(partial.read_text())
        partial.replace(self.folder / name)
        print('Saved: ' + name, flush=True)

    def query(self, name, sql):
        sql = "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SET TRANSACTION SNAPSHOT '" + self.snapshot + "'; " + sql + '; ROLLBACK;'
        self.write(name, ['psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1', '-c', sql], is_json=True)

    def shell_dump(self, name, kind, extra):
        template = self.templates[kind].replace('export PGPASSWORD="$PGPASSWORD"\n', '')
        # These values are reviewed constants or a validated snapshot ID, never credentials.
        excluded = '|'.join(self.templates['MANAGED_SCHEMAS'])
        data_excluded = '|'.join(self.templates['DATA_DUMP_EXCLUDED_SCHEMAS'] + ['cron', 'net'])
        env = {
            'EXCLUDED_SCHEMAS': data_excluded if kind == 'dumpDataScript' else excluded,
            'INCLUDED_SCHEMAS': '*', 'EXTRA_FLAGS': extra,
            'EXTRA_SED': '', 'RESERVED_ROLES': '|'.join(self.templates['RESERVED_ROLES']),
            'ALLOWED_CONFIGS': 'pgaudit.*|pgrst.*|session_replication_role|statement_timeout|track_io_timing',
        }
        # Auth/Storage definitions are forensic reference only; never restore wholesale.
        if name == 'auth-storage-reference.sql':
            env['EXCLUDED_SCHEMAS'] = ''
        local = self.folder / (name + '.client.sh')
        local.write_text(template)
        remote = self.copy(local, '.' + name + '.sh')
        args = ['env']
        for key, value in env.items():
            args.append(key + '=' + value)
        self.write(name, args + ['bash', remote])

    def run(self):
        os.umask(0o077)
        if self.credentials.is_symlink() or self.credentials.stat().st_uid != os.geteuid():
            raise RuntimeError('Unsafe credential directory.')
        self.credentials.chmod(0o700)
        password = self.credentials / 'source.pgpass'
        ca = self.credentials / 'supabase-root.crt'
        for path in (password, ca):
            if not path.is_file() or path.is_symlink() or path.stat().st_uid != os.geteuid():
                raise RuntimeError('Run the successful source connection check first.')
            path.chmod(0o600)
        result = source.command(['docker', 'compose', '--project-directory', str(self.project), 'ps', '-q', 'db'])
        self.container = result.stdout.strip()
        if result.returncode or not self.container or '\n' in self.container:
            raise RuntimeError('Local database container not found.')
        self.folder.mkdir(mode=0o700)
        print('Creating a private source backup. No import or cutover.', flush=True)
        try:
            self.copy(password, '.pgpass')
            self.copy(ca, '.crt')
            with self.hold_snapshot():
                flag = '--snapshot=' + self.snapshot
                self.shell_dump('roles.sql', 'dumpRoleScript', '')
                self.shell_dump('schema.sql', 'dumpSchemaScript', flag)
                self.shell_dump('data.sql', 'dumpDataScript', flag + ' --exclude-table storage.buckets_analytics')
                self.shell_dump('auth-storage-reference.sql', 'dumpSchemaScript', flag + ' --schema=auth|storage')
                self.write('full-source-reference.dump', ['pg_dump', '-Fc', '--no-owner', '--snapshot=' + self.snapshot])
                with (self.folder / 'full-source-reference.dump').open('rb') as archive:
                    if archive.read(5) != b'PGDMP':
                        raise RuntimeError('Invalid reference archive.')
                self.query('table-counts.json', "SELECT coalesce(json_agg(r ORDER BY r.schema_name,r.table_name),'[]'::json) FROM (SELECT n.nspname AS schema_name,c.relname AS table_name,(xpath('/row/n/text()',query_to_xml(format('SELECT count(*) AS n FROM %I.%I',n.nspname,c.relname),false,true,'')))[1]::text::bigint AS row_count FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.relkind='r' AND (n.nspname IN ('public','auth','storage') OR right(n.nspname,8)='_private')) r")
                self.query('cron-jobs-private.json', "SELECT coalesce(json_agg(r),'[]'::json) FROM (SELECT jobid,jobname,schedule,command,active,database,username FROM cron.job ORDER BY jobid) r")
                self.query('vault-secrets-private.json', "SELECT coalesce(json_agg(r),'[]'::json) FROM (SELECT id,name,description,decrypted_secret FROM vault.decrypted_secrets ORDER BY name) r")
                self.query('extensions.json', "SELECT json_agg(r) FROM (SELECT extname,extversion,nspname AS schema_name FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace ORDER BY extname) r")
                self.query('storage-manifest-private.json', "SELECT json_build_object('buckets',(SELECT json_agg(b) FROM storage.buckets b),'objects',(SELECT json_agg(o) FROM storage.objects o))")
                self.query('custom-auth-storage.json', "SELECT json_build_object('policies',(SELECT json_agg(p) FROM pg_policies p WHERE schemaname IN ('auth','storage')),'triggers',(SELECT json_agg(r) FROM (SELECT n.nspname AS schema_name,c.relname AS table_name,t.tgname,pg_get_triggerdef(t.oid,true) AS definition FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE NOT t.tgisinternal AND n.nspname IN ('auth','storage')) r))")
            artifacts = []
            for path in sorted(self.folder.iterdir()):
                if path.name.endswith(('.log', '.sh')):
                    continue
                digest = hashlib.sha256()
                with path.open('rb') as stream:
                    for block in iter(lambda: stream.read(1024 * 1024), b''):
                        digest.update(block)
                artifacts.append({'name': path.name, 'bytes': path.stat().st_size, 'sha256': digest.hexdigest()})
            manifest = {'status': 'export_complete', 'snapshot': self.snapshot,
                'source_project': 'tmxluzvymwldtxbaiekn', 'cli_template_commit': CLI_COMMIT,
                'created_utc': datetime.now(timezone.utc).isoformat(), 'artifacts': artifacts,
                'storage_file_contents_copied': False, 'restored': False, 'production_switched': False}
            (self.folder / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
            pointer = self.credentials / '.latest-export.pending'
            pointer.write_text(str(self.folder) + '\n')
            pointer.replace(self.credentials / 'latest-export.txt')
            print('EXPORT_OK: ' + str(self.folder), flush=True)
            print('Database backup saved. Storage file bodies still require transfer. Production has not switched.', flush=True)
        finally:
            if self.remote_files:
                source.command(['docker', 'exec', '--user', 'root', self.container, 'rm', '-f'] + self.remote_files)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--credentials-dir', type=Path, default=Path('/root/cloudshop-migration'))
    parser.add_argument('--project', type=Path, default=Path('/opt/cloudshop-supabase'))
    args = parser.parse_args()
    try:
        Exporter(args.credentials_dir, args.project, DUMP_TEMPLATES).run()
    except Exception as error:
        print(textwrap.fill('STOP: ' + str(error), width=78), file=sys.stderr)
        sys.exit(1)
