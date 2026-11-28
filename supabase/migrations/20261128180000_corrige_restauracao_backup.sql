-- Corrige a restauração de backups (função restaurar_backup_completo):
-- 1) DELETE/UPDATE em massa agora têm WHERE true: o Supabase carrega pg-safeupdate,
--    que recusa comandos sem WHERE (SQLSTATE 21000), mesmo dentro de funções.
-- 2) Colunas do backup são comparadas como conjunto (e não como lista ordenada),
--    evitando falso "Colunas incompatíveis" por diferença de collation entre
--    jsonb_object_keys (collation do banco) e pg_attribute (collation "C").
-- 3) A mensagem de incompatibilidade passa a listar colunas que sobram/faltam.
CREATE OR REPLACE FUNCTION public.restaurar_backup_completo(dados jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE t text; tabelas text[]:=tabelas_backup(); linha jsonb; colunas text; esperadas text[]; seq text; pk text; maior bigint; resultado jsonb:='{}';
BEGIN
 PERFORM pg_advisory_xact_lock(814701);
 FOREACH t IN ARRAY tabelas LOOP
   IF dados->t IS NULL OR jsonb_typeof(dados->t)<>'array' THEN RAISE EXCEPTION 'Backup incompleto: %',t; END IF;
   EXECUTE format('LOCK TABLE public.%I IN ACCESS EXCLUSIVE MODE',t);
 END LOOP;
 -- Apenas esta transação evita os gatilhos de normalização/versionamento de contas.
 PERFORM set_config('biblioteca.restaurando','on',true);
 FOR i IN REVERSE array_length(tabelas,1)..1 LOOP EXECUTE format('DELETE FROM public.%I WHERE true',tabelas[i]); END LOOP;
 FOREACH t IN ARRAY tabelas LOOP
   SELECT string_agg(format('%I',attname),',' ORDER BY attnum), array_agg(attname::text ORDER BY attname)
   INTO colunas,esperadas FROM pg_attribute WHERE attrelid=format('public.%I',t)::regclass AND attnum>0 AND NOT attisdropped AND attgenerated='';
   FOR linha IN SELECT value FROM jsonb_array_elements(dados->t) LOOP
     IF jsonb_typeof(linha)<>'object' THEN RAISE EXCEPTION 'Registro inválido no backup de %; restauração revertida',t; END IF;
     IF EXISTS(SELECT 1 FROM jsonb_object_keys(linha) k WHERE k<>ALL(esperadas))
        OR EXISTS(SELECT 1 FROM unnest(esperadas) c WHERE NOT jsonb_exists(linha,c)) THEN
       RAISE EXCEPTION 'Colunas incompatíveis no backup de %: sobram no backup [%], faltam no backup [%]; restauração revertida',t,
         (SELECT string_agg(k,', ') FROM jsonb_object_keys(linha) k WHERE k<>ALL(esperadas)),
         (SELECT string_agg(c,', ') FROM unnest(esperadas) c WHERE NOT jsonb_exists(linha,c));
     END IF;
     EXECUTE format('INSERT INTO public.%I (%s) OVERRIDING SYSTEM VALUE SELECT %s FROM jsonb_populate_record(NULL::public.%I,$1)',t,colunas,colunas,t) USING linha;
   END LOOP;
   resultado:=resultado||jsonb_build_object(t,jsonb_array_length(dados->t));
   FOR pk,seq IN SELECT attname,pg_get_serial_sequence(format('public.%I',t),attname) FROM pg_attribute
       WHERE attrelid=format('public.%I',t)::regclass AND attnum>0 AND NOT attisdropped LOOP
     IF seq IS NOT NULL THEN
       EXECUTE format('SELECT max(%I) FROM public.%I',pk,t) INTO maior;
       PERFORM setval(seq::regclass,coalesce(maior,1),maior IS NOT NULL);
     END IF;
   END LOOP;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM "Administrador" WHERE "admStatus" AND NOT "admProfessor") THEN RAISE EXCEPTION 'Backup não possui gestor ativo'; END IF;
 IF EXISTS(SELECT 1 FROM "Administrador" a JOIN "Usuario" u ON lower(btrim(a."admEmail"))=lower(btrim(u."usuEmail"))) THEN RAISE EXCEPTION 'Emails ambíguos no backup'; END IF;
 IF EXISTS(SELECT 1 FROM "MovimentacaoExemplar" me JOIN "Exemplar" e USING("idExemplar") WHERE
   (me."itemStatus" IN('Pendente','Aprovado') AND e."exeLivStatus" IS DISTINCT FROM 'Reservado') OR
   (me."itemStatus"='Ativo' AND e."exeLivStatus" IS DISTINCT FROM 'Emprestado')) THEN RAISE EXCEPTION 'Circulação inconsistente no backup'; END IF;
 UPDATE "RedefinicaoSenha" SET "usadoEm"=now() WHERE "usadoEm" IS NULL;
 UPDATE "EmailOutbox" SET lease_ate=NULL,lease_token=NULL WHERE true;
 DELETE FROM "RequisicaoIdempotente" WHERE true;
 UPDATE "SegurancaSessao" SET epoch=gen_random_uuid() WHERE id=1;
 PERFORM set_config('biblioteca.restaurando','off',true);
 RETURN resultado;
END $$;
REVOKE ALL ON FUNCTION public.restaurar_backup_completo(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.restaurar_backup_completo(jsonb) TO service_role;
NOTIFY pgrst, 'reload schema';
