-- Read-only migration inventory. Run on both source and destination using psql.
-- Does not export customer rows, password hashes, vault values or cron commands.
\set ON_ERROR_STOP on
BEGIN READ ONLY;
SELECT current_setting('server_version') AS postgres_version;
SELECT extname, extversion FROM pg_extension ORDER BY extname;
SELECT n.nspname AS schema_name, c.relname AS table_name,
       (xpath('/row/n/text()', query_to_xml(
          format('SELECT count(*) AS n FROM %I.%I', n.nspname,c.relname),
          false,true,'')))[1]::text::bigint AS row_count
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE c.relkind='r' AND
 (n.nspname IN ('public','auth','storage') OR right(n.nspname,8)='_private')
ORDER BY 1,2;
SELECT n.nspname AS schema_name, c.relname AS table_name,
 c.relrowsecurity AS rls_enabled, c.relforcerowsecurity AS rls_forced,
 c.relacl::text AS grants
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE c.relkind IN ('r','v','p') AND
 (n.nspname IN ('public','auth','storage') OR right(n.nspname,8)='_private')
ORDER BY 1,2;
SELECT schemaname,tablename,policyname,roles,cmd,qual,with_check
FROM pg_policies ORDER BY 1,2,3;
SELECT id,public,file_size_limit,allowed_mime_types FROM storage.buckets ORDER BY id;
SELECT bucket_id,count(*) AS objects,
 coalesce(sum((metadata->>'size')::numeric),0) AS bytes
FROM storage.objects GROUP BY bucket_id ORDER BY bucket_id;
SELECT jobname,schedule,active FROM cron.job ORDER BY jobname;
SELECT name FROM vault.secrets ORDER BY name;
COMMIT;
