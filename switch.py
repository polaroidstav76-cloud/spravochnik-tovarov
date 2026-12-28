#!/usr/bin/env python3
"""Final staging refresh and owner gateway activation. Never replaces data after public exposure."""
import argparse
from datetime import datetime,timezone
import hashlib
import importlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import textwrap
import time
import urllib.request

HELPER_COMMIT='44eb3ccddf466ce6c38ab78943a1299df3a206a8'
HELPERS = {'source.py': '12fb905195126a22bc06a3b7a2e7d7a6b34dc5135a16a5c64e969d36956b4dbf', 'export.py': '9a8b7c4c520a85227d3891fedd6aa3aa4df6aa90ba5676bd7b8cf129dce852ac', 'restore.py': '1a01adbf10d526dffbbe830aa4646e0a56118eec779cb78931d8c4b066ed61b7', 'runtime.py': 'c07d362d20dd32c875d162a49ef547b82f6d75cf63f99b13a1266652e13b0448'}
GENERATION='firstvds-20261228'
PUBLIC='https://foto-26.ru/api/cloudshop'
CORE=['api-gw','rest','functions','storage','imgproxy','auth']


def get_json(url,headers=None):
    with urllib.request.urlopen(urllib.request.Request(url,headers=headers or {}),timeout=30) as response:
        value=response.read(65536)
        return json.loads(value),response.headers


def helpers(directory):
    for name,digest in HELPERS.items():
        target=directory/name
        if target.is_file() and not target.is_symlink() and hashlib.sha256(target.read_bytes()).hexdigest()==digest:
            continue
        url='https://raw.githubusercontent.com/polaroidstav76-cloud/spravochnik-tovarov/'+HELPER_COMMIT+'/'+name
        with urllib.request.urlopen(url,timeout=30) as response:
            value=response.read(1024*1024)
        if hashlib.sha256(value).hexdigest()!=digest:
            raise RuntimeError('Migration helper checksum mismatch: '+name)
        pending=directory/(name+'.pending')
        pending.write_bytes(value);pending.chmod(0o600);pending.replace(target)


def check_gateway(generation):
    data,_=get_json('http://127.0.0.1:3000/api/cloudshop/public-config',{'Host':'foto-26.ru'})
    if data.get('gatewayVersion')!='firstvds-v1' or data.get('generation')!=generation:
        raise RuntimeError('Photo-site gateway is not at the expected version/generation. No data replacement allowed.')
    return data


def install_site_env(path,backup,values):
    if path.is_symlink() or not path.is_file():
        raise RuntimeError('Unexpected photo-site environment file.')
    if not backup.exists():
        shutil.copyfile(path,backup);backup.chmod(0o600)
    updates={'CLOUDSHOP_BACKEND':GENERATION,'CLOUDSHOP_LOCAL_ANON_KEY':values['ANON_KEY'],
        'CLOUDSHOP_LOCAL_PUBLISHABLE_KEY':values.get('SUPABASE_PUBLISHABLE_KEY',''),
        'SUPABASE_URL':'http://127.0.0.1:18000','SUPABASE_KEY':values['SERVICE_ROLE_KEY']}
    lines=[];seen=set()
    for line in path.read_text().splitlines():
        key=line.split('=',1)[0]
        if key in updates:
            line=key+'='+updates[key];seen.add(key)
        lines.append(line)
    lines += [key+'='+value for key,value in updates.items() if key not in seen]
    original=path.stat();temporary=path.with_name('.foto26.env.migration-pending')
    temporary.write_text('\n'.join(lines)+'\n')
    temporary.chmod(original.st_mode & 0o777)
    os.chown(temporary,original.st_uid,original.st_gid)
    temporary.replace(path)


def source_is_paused(source,exporter,root,project):
    client=exporter.Exporter(root,project,exporter.DUMP_TEMPLATES)
    found=source.command(['docker','compose','--project-directory',str(project),'ps','-q','db'])
    client.container=found.stdout.strip()
    if found.returncode or not client.container:
        raise RuntimeError('Local database client is unavailable.')
    try:
        client.copy(root/'source.pgpass','.pgpass');client.copy(root/'supabase-root.crt','.crt')
        result=source.command(client.client(['psql','-X','-qAt','-v','ON_ERROR_STOP=1','-c','SELECT count(*) FROM cron.job WHERE active;']))
        if result.returncode or result.stdout.strip()!='0':
            raise RuntimeError('Original scheduled jobs are not paused. Source remains untouched by this script.')
    finally:
        source.command(['docker','exec','--user','root',client.container,'rm','-f']+client.remote_files)


def rewrite_function_endpoints(source,root,project):
    found=source.command(['docker','compose','--project-directory',str(project),'ps','-q','db'])
    container=found.stdout.strip()
    if found.returncode or not container:
        raise RuntimeError('Local database not available for endpoint adjustment.')
    # Definitions only. Customer rows, amounts, hashes and stored file URLs are not edited.
    sql="""BEGIN;
DO $migration$
DECLARE r record;
BEGIN
 FOR r IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE p.prokind='f' AND (n.nspname='public' OR right(n.nspname,8)='_private')
 AND position('https://tmxluzvymwldtxbaiekn.supabase.co' in pg_get_functiondef(p.oid))>0
 LOOP
  EXECUTE replace(pg_get_functiondef(r.oid),'https://tmxluzvymwldtxbaiekn.supabase.co','https://foto-26.ru/api/cloudshop');
 END LOOP;
 IF EXISTS(SELECT 1 FROM cron.job) THEN RAISE EXCEPTION 'SCHEDULES_MUST_STAY_PAUSED'; END IF;
END $migration$;
COMMIT;"""
    local=root/'endpoint-adjustment.sql';local.write_text(sql);local.chmod(0o600)
    remote='/tmp/cloudshop-endpoint-adjustment.sql'
    try:
        if source.command(['docker','cp',str(local),container+':'+remote]).returncode:
            raise RuntimeError('Cannot stage endpoint configuration.')
        with (root/'endpoint-adjustment.private.log').open('wb') as log:
            done=subprocess.run(['docker','exec','--user','root',container,'psql','-X','-q','-v','ON_ERROR_STOP=1','-h','127.0.0.1','-U','postgres','-d','postgres','-f',remote],stdout=log,stderr=log,timeout=120)
        if done.returncode:
            raise RuntimeError('Endpoint adjustment failed; private diagnostics retained.')
    finally:
        source.command(['docker','exec','--user','root',container,'rm','-f',remote])


def activate(root,project,site_env,runtime):
    # This function is safe to retry: it never truncates, exports or imports tables.
    values=runtime.env_values(project/'.env')
    marker=root/'cutover-started.json'
    if not marker.exists():
        marker.write_text(json.dumps({'generation':GENERATION,'started_utc':datetime.now(timezone.utc).isoformat()})+'\n')
    install_site_env(site_env,root/'foto26-env-before-switch.private',values)
    subprocess.run(['systemctl','restart','foto26'],check=True)
    ready=False
    for _ in range(25):
        try:
            check_gateway(GENERATION);ready=True;break
        except Exception:
            time.sleep(1)
    if not ready:
        raise RuntimeError('Public configuration is being activated. Do not refresh/import the database; retry this script to finish activation.')
    headers={'Origin':'https://polaroidstav76-cloud.github.io'}
    config,response_headers=get_json(PUBLIC+'/public-config',headers)
    if config.get('generation')!=GENERATION or response_headers.get('Access-Control-Allow-Origin')!=headers['Origin']:
        raise RuntimeError('Public gateway or browser CORS check failed after activation. Do not replace data.')
    _,health_headers=get_json(PUBLIC+'/auth/v1/health',headers)
    if health_headers.get('X-Cloudshop-Generation')!=GENERATION:
        raise RuntimeError('Public Auth did not confirm the new generation.')
    get_json(PUBLIC+'/rest/v1/products?select=id&limit=1',{'Authorization':'Bearer '+values['SERVICE_ROLE_KEY']})
    report={'status':'cutover_complete','generation':GENERATION,'completed_utc':datetime.now(timezone.utc).isoformat(),
        'new_database_scheduler_enabled':False,'old_database_scheduler_paused':True,
        'storage_file_contents_copied':False,'latest_restore':(root/'latest-restore.txt').read_text().strip()}
    (root/'cutover-complete.json').write_text(json.dumps(report,indent=2)+'\n')
    print('CUTOVER_OK: the existing GitHub app gateway now uses FirstVDS.',flush=True)
    print('Refresh the employee page and sign in with the normal employee account password.',flush=True)
    print('Remaining: scheduled jobs activation and historical Storage file bodies. Original project retained.',flush=True)


def run(root,project,site_env,directory):
    os.umask(0o077)
    helpers(directory)
    source=importlib.import_module('source');runtime=importlib.import_module('runtime')
    if (root/'cutover-started.json').exists():
        print('Continuing activation only. Existing database records will not be replaced.',flush=True)
        activate(root,project,site_env,runtime);return
    if re_backend_local(site_env):
        raise RuntimeError('Local backend already configured. Database replacement is forbidden.')
    check_gateway('managed')
    ready=json.loads((root/'runtime-ready.json').read_text())
    if ready.get('status')!='runtime_ready':
        raise RuntimeError('Private runtime checks must pass before final refresh.')
    exporter=importlib.import_module('export');restore=importlib.import_module('restore')
    old,manifest=restore.verify_export(root)
    schedule_backup=root/'cron-before-switch.private.json'
    if not schedule_backup.exists():
        shutil.copyfile(old/'cron-jobs-private.json',schedule_backup);schedule_backup.chmod(0o600)
    source_is_paused(source,exporter,root,project)
    print('Taking the final consistent source export. No public switch yet.',flush=True)
    exporter.Exporter(root,project,exporter.DUMP_TEMPLATES).run()
    subprocess.run(['docker','compose','--project-directory',str(project),'stop']+CORE,check=True)
    restore.Restore(root,project,refresh_staging=True).run()
    runtime.run(root,project,Path('/opt/foto26/cloudshop-public-config.json'))
    rewrite_function_endpoints(source,root,project)
    print('Final restore and private API checks passed. Activating the owner gateway.',flush=True)
    activate(root,project,site_env,runtime)


def re_backend_local(path):
    if not path.exists():return False
    for line in path.read_text().splitlines():
        if line.startswith('CLOUDSHOP_BACKEND=') and line.split('=',1)[1].strip('\"\x27')==GENERATION:return True
    return False


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--credentials-dir',type=Path,default=Path('/root/cloudshop-migration'))
    parser.add_argument('--project',type=Path,default=Path('/opt/cloudshop-supabase'))
    parser.add_argument('--site-env',type=Path,default=Path('/etc/foto26.env'))
    args=parser.parse_args()
    try:
        run(args.credentials_dir,args.project,args.site_env,Path(__file__).parent)
    except Exception as error:
        print(textwrap.fill('STOP: '+str(error),width=78),file=sys.stderr)
        sys.exit(1)
