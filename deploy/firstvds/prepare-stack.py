#!/usr/bin/env python3
"""Prepare an isolated Supabase configuration. Never starts services or imports data."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

UPSTREAM = '02d307f7d74434d82c370756ceb874c1cd633a6e'


def run(args, cwd=None):
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError('Command failed: ' + args[0] + '. No credentials printed.')
    return result.stdout


def prepare(source, target):
    os.umask(0o077)
    if run(['git', '-C', str(source), 'rev-parse', 'HEAD']).strip() != UPSTREAM:
        raise RuntimeError('Source revision differs from reviewed revision. Stop and report its commit ID.')
    if run(['git', '-C', str(source), 'status', '--porcelain', '--', 'docker']).strip():
        raise RuntimeError('Source docker files have local changes. Refusing to overwrite.')
    if target.exists():
        raise RuntimeError('Target already exists. Nothing overwritten; do not delete it.')
    for tool in ('docker', 'openssl', 'node'):
        if not shutil.which(tool):
            raise RuntimeError('Missing prerequisite: ' + tool)
    if int(run(['node', '-p', 'process.versions.node.split(".")[0]']).strip()) < 16:
        raise RuntimeError('Node 16 or newer is required for offline key generation.')
    run(['docker', 'compose', 'version'])
    shutil.copytree(source / 'docker', target)
    target.chmod(0o700)
    shutil.copyfile(target / '.env.example', target / '.env')
    (target / '.env').chmod(0o600)
    # Official scripts print keys. Capture output privately and never print it.
    run(['sh', 'utils/generate-keys.sh', '--update-env'], target)
    run(['sh', 'utils/add-new-auth-keys.sh', '--update-env'], target)
    values = {
        'COMPOSE_FILE': 'docker-compose.yml:compose.cloudshop.yml',
        'SUPABASE_PUBLIC_URL': 'http://127.0.0.1:18000',
        'API_EXTERNAL_URL': 'http://127.0.0.1:18000/auth/v1',
        'SITE_URL': 'https://polaroidstav76-cloud.github.io/spravochnik-tovarov/',
        'DISABLE_SIGNUP': 'true',
        'ENABLE_EMAIL_SIGNUP': 'false',
        'ENABLE_PHONE_SIGNUP': 'false',
        'ENABLE_ANONYMOUS_USERS': 'false',
        # Keep JWT verification on until each public function's gate is reviewed.
        'FUNCTIONS_VERIFY_JWT': 'true',
        'FUNCTIONS_MEMORY_LIMIT': '768m',
        'OPENAI_API_KEY': '',
        'POOLER_TENANT_ID': 'cloudshop-local',
    }
    lines = (target / '.env').read_text().splitlines()
    seen = set()
    for index, line in enumerate(lines):
        key = line.split('=', 1)[0]
        if key in values:
            lines[index] = key + '=' + values[key]
            seen.add(key)
    lines += [key + '=' + value for key, value in values.items() if key not in seen]
    (target / '.env').write_text('\n'.join(lines) + '\n')
    override = '''name: cloudshop-local
services:
  db:
    mem_limit: 768m
    shm_size: 256m
    ports:
      - "127.0.0.1:15432:5432"
  api-gw:
    profiles: [runtime]
    ports: !override
      - "127.0.0.1:18000:8000"
  auth:
    profiles: [runtime]
  rest:
    profiles: [runtime]
  storage:
    profiles: [runtime]
  imgproxy:
    profiles: [runtime]
  realtime:
    profiles: [runtime]
  functions:
    profiles: [runtime]
  studio:
    profiles: [maintenance]
  meta:
    profiles: [maintenance]
  supavisor:
    profiles: [maintenance]
    ports: !override
      - "127.0.0.1:15433:5432"
      - "127.0.0.1:16543:6543"
'''
    (target / 'compose.cloudshop.yml').write_text(override)
    command = ['docker', 'compose', '--profile', 'runtime', '--profile', 'maintenance', 'config', '--format', 'json']
    config = json.loads(run(command, target))
    for service in config['services'].values():
        for port in service.get('ports', []):
            if port.get('host_ip') != '127.0.0.1':
                raise RuntimeError('Unsafe public port found. Do not start services.')
    if not config['services']['db']['image'].startswith('supabase/postgres:17.'):
        raise RuntimeError('Postgres major version must match source version 17.')
    for name in ('.env', '.env.old'):
        if (target / name).exists():
            (target / name).chmod(0o600)
    (target / '.supabase-version').write_text('ref=' + UPSTREAM + '\n')
    (target / '.cloudshop-prepared').write_text('Configuration only; no services started.\n')
    print('PREPARED: ' + str(target))
    print('Ports are localhost-only. No services started, no data imported, no production URLs changed.')
    print('Keep .env private. Do not send screenshots of it.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=Path, default=Path('/opt/cloudshop-supabase-src'))
    parser.add_argument('--target', type=Path, default=Path('/opt/cloudshop-supabase'))
    args = parser.parse_args()
    try:
        prepare(args.source, args.target)
    except Exception as error:
        print('STOP: ' + str(error), file=sys.stderr)
        sys.exit(1)
