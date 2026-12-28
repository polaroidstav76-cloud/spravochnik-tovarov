#!/usr/bin/env python3
"""Prepare published functions and start the private API; no public-site cutover."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import urllib.error
import urllib.request

import source

FUNCTION_COMMIT = 'ad9aaaf8b758150d5eaf4ba9dbef417db6c5a413'
FUNCTION_FILES = {'daily-backup': {'sha256': '97ea681d811ae3837a6be44cecfd5c176f3fd8e758d92c95dc3dde333e33b9ea', 'verify_jwt': False}, 'print-bridge': {'sha256': '30e98a30fc2c7e5566fec2f7e53b2b1c4c613e56e0ba0dd07df194be549a2530', 'verify_jwt': False}, 'print-dispatch-worker': {'sha256': '957549daf358a7f38149fc47c5df49d902aac99ba0e370763cb1ab7a844c0e53', 'verify_jwt': False}, 'attendance-device': {'sha256': '8a55279c79b0e635df06d1de5750bef82a03c469e1f65f672bc7129decb0b29e', 'verify_jwt': False}, 'memories': {'sha256': '445a0885bae4fcfbb5bcba7469af1f3192d277f935ac9a3b12d837245c618e14', 'verify_jwt': False}, 'staff-admin': {'sha256': 'cce1640a8b20eaef31c51830bba670cc3f2bb7f919811154dec1f7366985ba8b', 'verify_jwt': True}, 'print-runtime': {'sha256': 'f42a7d526eea80c10ea0047a3307dd6bf2b668e4d050bb106732abe6c9083009', 'verify_jwt': False}, 'payroll-unlock': {'sha256': '986f19699ff9a35d82dda15e5439dfae9007f4426fccfecdbe46f0e992bcccea', 'verify_jwt': False}, 'photo-links': {'sha256': '995be7fd05a1f21821e9ba50204b932810c8e5032972e95e043ffae58da59e24', 'verify_jwt': False}, 'telegram-purchase': {'sha256': '12e1059ef21da332c2db8eccc1ff113a4876ed12f760c69f1b3a450533148b25', 'verify_jwt': False}}


def get_file(slug):
    url = 'https://raw.githubusercontent.com/polaroidstav76-cloud/spravochnik-tovarov/' + FUNCTION_COMMIT + '/deploy/firstvds/functions/' + slug + '/index.ts'
    with urllib.request.urlopen(url,timeout=30) as response:
        value=response.read(1024*1024)
    if hashlib.sha256(value).hexdigest()!=FUNCTION_FILES[slug]['sha256']:
        raise RuntimeError('Function checksum mismatch: '+slug)
    return value


def jwt_router(text):
    original="if (req.method !== 'OPTIONS' && VERIFY_JWT) {"
    policy={slug:meta['verify_jwt'] for slug,meta in FUNCTION_FILES.items()}
    replacement="if (req.method !== 'OPTIONS' && ("+json.dumps(policy,separators=(',',':'))+"[service_name] ?? true)) {"
    if replacement in text:
        return text
    if text.count(original)!=1:
        raise RuntimeError('Unexpected Edge router version; refusing to alter its security checks.')
    return text.replace(original,replacement)


def env_values(path):
    values={}
    for line in path.read_text().splitlines():
        if not line or line.lstrip().startswith('#') or '=' not in line:
            continue
        key,value=line.split('=',1)
        if len(value)>1 and value[0]==value[-1] and value[0] in ('"',"'"):
            value=value[1:-1]
        values[key]=value
    return values


def update_env(path):
    updates={'ENABLE_EMAIL_SIGNUP':'true','DISABLE_SIGNUP':'true','FUNCTIONS_VERIFY_JWT':'true',
        'API_EXTERNAL_URL':'https://foto-26.ru/api/cloudshop/auth/v1',
        'SUPABASE_PUBLIC_URL':'https://foto-26.ru/api/cloudshop'}
    seen=set();lines=[]
    for line in path.read_text().splitlines():
        key=line.split('=',1)[0]
        if key in updates:
            line=key+'='+updates[key];seen.add(key)
        lines.append(line)
    lines += [key+'='+value for key,value in updates.items() if key not in seen]
    temporary=path.with_name('.env.runtime-pending')
    temporary.write_text('\n'.join(lines)+'\n');temporary.chmod(0o600);temporary.replace(path)


def local_request(path,values,method='GET',body=None):
    headers={'apikey':values['ANON_KEY']}
    if path.startswith('/rest/'):
        headers['apikey']=values['SERVICE_ROLE_KEY']
        headers['Authorization']='Bearer '+values['SERVICE_ROLE_KEY']
    if body is not None:
        headers['Content-Type']='application/json'
    req=urllib.request.Request('http://127.0.0.1:18000'+path,headers=headers,method=method,data=body)
    try:
        with urllib.request.urlopen(req,timeout=60) as response:
            response.read(65536)
            return response.status
    except urllib.error.HTTPError as error:
        return error.code


def run(root,project,public_config):
    os.umask(0o077)
    restored=Path((root/'latest-restore.txt').read_text().strip())
    if restored.is_symlink() or restored.resolve().parent!=root.resolve():
        raise RuntimeError('Unexpected restore path.')
    result=json.loads((restored/'result.json').read_text())
    if result.get('status')!='restore_complete' or result.get('production_switched'):
        raise RuntimeError('A successful isolated restore is required first.')
    env=project/'.env'
    if env.is_symlink() or env.stat().st_uid!=os.geteuid():
        raise RuntimeError('Unexpected environment file owner or symlink.')
    stage=root/'runtime-staging'
    stage.mkdir(mode=0o700,exist_ok=True)
    for slug in FUNCTION_FILES:
        value=get_file(slug)
        target=project/'volumes/functions'/slug/'index.ts'
        if target.exists() and target.read_bytes()!=value:
            raise RuntimeError('Function already exists with different contents: '+slug)
        target.parent.mkdir(parents=True,exist_ok=True)
        target.write_bytes(value)
    router=project/'volumes/functions/main/index.ts'
    current=router.read_text();updated=jwt_router(current)
    if not (stage/'main-before-runtime.ts').exists():
        (stage/'main-before-runtime.ts').write_text(current)
    router.write_text(updated)
    if not (stage/'env-before-runtime.private').exists():
        shutil.copyfile(env,stage/'env-before-runtime.private')
        (stage/'env-before-runtime.private').chmod(0o600)
    update_env(env)
    print('Functions checked and staged. Starting private API; first image download can take several minutes.',flush=True)
    result=subprocess.run(['docker','compose','--project-directory',str(project),'--profile','runtime',
        'up','-d','--wait','--wait-timeout','240','auth','storage','api-gw','rest','functions'])
    if result.returncode:
        raise RuntimeError('Private runtime did not become healthy. Public site was not switched.')
    values=env_values(env)
    tests=[('/auth/v1/health','GET',None,{200}),
        ('/rest/v1/products?select=id&limit=1','GET',None,{200}),
        ('/functions/v1/staff-admin','GET',None,{401,403}),
        ('/functions/v1/daily-backup','POST',b'{}',{401,403})]
    for path,method,body,expected in tests:
        status=local_request(path,values,method,body)
        if status not in expected:
            raise RuntimeError('Private API check failed: '+path.split('?')[0]+' HTTP '+str(status))
        print('Checked: '+path.split('?')[0]+' HTTP '+str(status),flush=True)
    # This descriptor contains public client keys only, never service-role keys or JWT secrets.
    descriptor={'generation':'firstvds-20261228','url':'https://foto-26.ru/api/cloudshop',
        'publishableKey':values.get('SUPABASE_PUBLISHABLE_KEY') or values['ANON_KEY'],
        'legacyAnonKey':values['ANON_KEY']}
    public_config.parent.mkdir(parents=True,exist_ok=True)
    temporary=public_config.with_name('.cloudshop-public-config.pending')
    temporary.write_text(json.dumps(descriptor,indent=2)+'\n');temporary.chmod(0o644);temporary.replace(public_config)
    (root/'runtime-ready.json').write_text(json.dumps({'status':'runtime_ready','production_switched':False,
        'restore':str(restored),'public_descriptor':str(public_config)},indent=2)+'\n')
    print('RUNTIME_OK: private API and published functions are ready. Public site has not switched.',flush=True)


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--credentials-dir',type=Path,default=Path('/root/cloudshop-migration'))
    parser.add_argument('--project',type=Path,default=Path('/opt/cloudshop-supabase'))
    parser.add_argument('--public-config',type=Path,default=Path('/opt/foto26/cloudshop-public-config.json'))
    args=parser.parse_args()
    try:
        run(args.credentials_dir,args.project,args.public_config)
    except Exception as error:
        print(textwrap.fill('STOP: '+str(error),width=78),file=sys.stderr)
        sys.exit(1)
