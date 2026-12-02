-- foto-26.ru reads cards server-side with the secret/service_role API key.
-- That caller has no employee auth.uid(); keep staff access and allow only the
-- trusted server role as well. Anonymous and non-staff sessions still see no cards.
do $migration$
declare definition text;
begin
 definition:=pg_get_functiondef('public.loyalty_find_customers(text)'::regprocedure);
 if position('where public.is_staff() and (' in definition)=0 then
  raise exception 'Unexpected loyalty lookup definition; review before changing access';
 end if;
 definition:=replace(definition,'where public.is_staff() and (',E'where (public.is_staff() or auth.role() = ''service_role'') and (');
 execute definition;
end $migration$;
