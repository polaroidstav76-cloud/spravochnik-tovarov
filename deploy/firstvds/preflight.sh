#!/usr/bin/env bash
# Read-only FirstVDS capacity check. Does not read credentials or change services.
set -euo pipefail
printf 'Cloudshop FirstVDS preflight\n'
date -u '+UTC %Y-%m-%d %H:%M:%S'
printf '\nSystem\n'
uname -sm
getconf _NPROCESSORS_ONLN
printf '\nMemory\n'
free -m
printf '\nDisk\n'
df -h / /opt /var/lib
printf '\nExisting services\n'
for service in foto26 nginx postgresql docker; do
  printf '%s: ' "$service"
  systemctl is-active "$service" || true
done
printf '\nListening application ports (no process arguments)\n'
ss -lnt | awk 'NR==1 || $4 ~ /:(80|443|3000|5432|54322|6543|8000|8443)$/ '
printf '\nTools\n'
for tool in node psql pg_dump docker nginx; do
  command -v "$tool" || true
done
if command -v docker >/dev/null; then
  docker compose version || true
  docker ps --format '{{.Names}} {{.Status}}' || true
fi
printf '\nNo configuration, password, database or service was changed.\n'
