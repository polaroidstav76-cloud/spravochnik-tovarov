#!/usr/bin/env python3
"""Read-only source connection check; credentials never appear in command arguments."""
import argparse
import getpass
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

HOST = 'aws-1-eu-west-1.pooler.supabase.com'
USER = 'postgres.tmxluzvymwldtxbaiekn'


def command(args):
    return subprocess.run(args, capture_output=True, text=True, timeout=60)


def escape(value):
    return value.replace('\\', '\\\\').replace(':', '\\:')


def check(directory, project, new_password=False):
    os.umask(0o077)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_uid != os.geteuid():
        raise RuntimeError('Credential directory has an unexpected owner or is a symlink.')
    directory.chmod(0o700)
    saved = directory / 'source.pgpass'
    result = command(['docker', 'compose', '--project-directory', str(project), 'ps', '-q', 'db'])
    container = result.stdout.strip()
    if result.returncode or not container or '\n' in container:
        raise RuntimeError('Destination database container not found. No credentials changed.')
    password = None
    pending = None
    remote = '/tmp/cloudshop-source-' + secrets.token_hex(12) + '.pgpass'
    try:
        if saved.exists() and not new_password:
            if saved.is_symlink() or saved.stat().st_uid != os.geteuid():
                raise RuntimeError('Saved credential file is unsafe.')
            saved.chmod(0o600)
            local = saved
        else:
            password = getpass.getpass('New Supabase DATABASE password (hidden): ')
            if not password or '\n' in password or '\r' in password:
                raise RuntimeError('Password must be nonempty and contain no line breaks.')
            fd, name = tempfile.mkstemp(prefix='.pending-', dir=directory)
            pending = Path(name)
            with os.fdopen(fd, 'w') as stream:
                stream.write(f'{HOST}:5432:postgres:{USER}:{escape(password)}\n')
            pending.chmod(0o600)
            local = pending
        result = command(['docker', 'cp', str(local), container + ':' + remote])
        if result.returncode:
            raise RuntimeError('Cannot copy the protected credential file into the local database container.')
        result = command([
            'docker', 'exec', '--user', 'root',
            '-e', 'PGPASSFILE=' + remote,
            '-e', 'PGSSLMODE=verify-full',
            '-e', 'PGSSLROOTCERT=/etc/ssl/certs/ca-certificates.crt',
            '-e', 'PGCONNECT_TIMEOUT=15', container,
            'psql', '-X', '-w', '-v', 'ON_ERROR_STOP=1',
            '-h', HOST, '-p', '5432', '-U', USER, '-d', 'postgres', '-At',
            '-c', "SELECT 'SOURCE_OK|' || current_database() || '|' || count(*) FROM public.products;",
        ])
        if result.returncode or not result.stdout.strip().startswith('SOURCE_OK|postgres|'):
            detail = result.stderr.strip()
            if password:
                detail = detail.replace(password, '[hidden]')
            raise RuntimeError('Source connection failed: ' + detail)
        if pending:
            os.replace(pending, saved)
            pending = None
        print('CONNECTION_OK: source database is readable; TLS certificate verified.')
        print('Password saved only in the protected migration directory. No data imported or changed.')
    finally:
        # Always remove only the temporary credential file created by this check.
        command(['docker', 'exec', '--user', 'root', container, 'rm', '-f', remote])
        if pending:
            pending.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--credentials-dir', type=Path, default=Path('/root/cloudshop-migration'))
    parser.add_argument('--project', type=Path, default=Path('/opt/cloudshop-supabase'))
    parser.add_argument('--new-password', action='store_true')
    args = parser.parse_args()
    try:
        check(args.credentials_dir, args.project, args.new_password)
    except Exception as error:
        print('STOP: ' + str(error), file=sys.stderr)
        sys.exit(1)
