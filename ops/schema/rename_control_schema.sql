-- 관리자 연결에서 실행한다. DO 문 전체가 실패하면 DDL도 롤백된다.
-- 기존 데이터와 OID, 권한을 유지하며 수집 제어 스키마의 이름만 바꾼다.
DO $rename$
DECLARE
    old_oid oid;
    new_oid oid;
    schema_oid oid;
    mode text;
    r record;
    count_value bigint;
    counts_before jsonb := '{}'::jsonb;
    counts_after jsonb := '{}'::jsonb;
    objects_before jsonb;
    objects_after jsonb;
    namespace_before jsonb;
    namespace_after jsonb;
    sequence_before jsonb := '{}'::jsonb;
    sequence_after jsonb := '{}'::jsonb;
    sequence_state jsonb;
    definition text;
    changed_definition text;
    changed_path text;
    functions_changed integer := 0;
    role_settings_changed integer := 0;
BEGIN
    PERFORM set_config('lock_timeout','5s',true);
    PERFORM set_config('statement_timeout','120s',true);
    CREATE TEMP TABLE IF NOT EXISTS _control_schema_rename_receipt(receipt jsonb);
    SELECT oid INTO old_oid FROM pg_namespace WHERE nspname='control649';
    SELECT oid INTO new_oid FROM pg_namespace WHERE nspname='control';
    IF old_oid IS NOT NULL AND new_oid IS NOT NULL THEN
        RAISE EXCEPTION 'BOTH_CONTROL_SCHEMAS_EXIST';
    END IF;
    IF old_oid IS NULL AND new_oid IS NULL THEN
        INSERT INTO _control_schema_rename_receipt VALUES (jsonb_build_object('mode','NOT_PRESENT','dataModified',false));
        RETURN;
    END IF;
    schema_oid := COALESCE(old_oid,new_oid);
    mode := CASE WHEN old_oid IS NULL THEN 'ALREADY_CURRENT' ELSE 'RENAMED' END;
    SELECT jsonb_build_object('owner',nspowner,'acl',nspacl::text) INTO namespace_before
        FROM pg_namespace WHERE oid=schema_oid;
    SELECT jsonb_object_agg(c.relname,jsonb_build_object('oid',c.oid,'owner',c.relowner,'acl',c.relacl::text,'kind',c.relkind))
        INTO objects_before FROM pg_class c WHERE c.relnamespace=schema_oid;
    FOR r IN SELECT c.relname,n.nspname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE c.relnamespace=schema_oid AND c.relkind IN ('r','p')
    LOOP
        EXECUTE format('SELECT count(*) FROM %I.%I',r.nspname,r.relname) INTO count_value;
        counts_before := counts_before || jsonb_build_object(r.relname,count_value);
    END LOOP;
    FOR r IN SELECT c.relname,n.nspname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE c.relnamespace=schema_oid AND c.relkind='S'
    LOOP
        EXECUTE format('SELECT jsonb_build_object(''last_value'',last_value,''is_called'',is_called) FROM %I.%I',r.nspname,r.relname)
            INTO sequence_state;
        sequence_before := sequence_before || jsonb_build_object(r.relname,sequence_state);
    END LOOP;
    IF old_oid IS NOT NULL THEN
        ALTER SCHEMA control649 RENAME TO control;
    END IF;

    -- 함수 내부 SQL과 함수별 search_path는 문자열이므로 명시적으로 갱신한다.
    -- control649:<id> 형태의 기존 근거 ID와 trader_control649 역할명은 보존한다.
    FOR r IN SELECT p.oid,p.proowner,p.proacl::text AS acl,pg_get_functiondef(p.oid) AS body
        FROM pg_proc p WHERE p.prokind IN ('f','p') AND
        (p.prosrc ~ '\mcontrol649\M(?!:)' OR array_to_string(p.proconfig,',') ~ '\mcontrol649\M(?!:)')
    LOOP
        changed_definition := regexp_replace(r.body,'\mcontrol649\M(?!:)','control','g');
        IF changed_definition <> r.body THEN
            EXECUTE changed_definition;
            IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid=r.oid AND p.proowner=r.proowner AND p.proacl::text IS NOT DISTINCT FROM r.acl) THEN
                RAISE EXCEPTION 'FUNCTION_IDENTITY_OR_PRIVILEGES_CHANGED';
            END IF;
            functions_changed := functions_changed+1;
        END IF;
    END LOOP;

    FOR r IN SELECT roles.rolname,databases.datname,config.setting
        FROM pg_db_role_setting settings
        LEFT JOIN pg_roles roles ON roles.oid=settings.setrole
        LEFT JOIN pg_database databases ON databases.oid=settings.setdatabase
        CROSS JOIN LATERAL unnest(settings.setconfig) config(setting)
        WHERE config.setting LIKE 'search_path=%' AND config.setting ~ '\mcontrol649\M'
    LOOP
        changed_path := regexp_replace(substring(r.setting FROM 13),'\mcontrol649\M','control','g');
        IF changed_path !~ '^[A-Za-z0-9_$", ]+$' THEN
            RAISE EXCEPTION 'SEARCH_PATH_REQUIRES_MANUAL_REVIEW';
        END IF;
        IF r.rolname IS NOT NULL AND r.datname IS NOT NULL THEN
            EXECUTE format('ALTER ROLE %I IN DATABASE %I SET search_path TO %s',r.rolname,r.datname,changed_path);
        ELSIF r.rolname IS NOT NULL THEN
            EXECUTE format('ALTER ROLE %I SET search_path TO %s',r.rolname,changed_path);
        ELSIF r.datname IS NOT NULL THEN
            EXECUTE format('ALTER DATABASE %I SET search_path TO %s',r.datname,changed_path);
        ELSE
            RAISE EXCEPTION 'UNEXPECTED_GLOBAL_SEARCH_PATH';
        END IF;
        role_settings_changed := role_settings_changed+1;
    END LOOP;

    FOR r IN SELECT c.relname FROM pg_class c WHERE c.relnamespace=schema_oid AND c.relkind IN ('r','p')
    LOOP
        EXECUTE format('SELECT count(*) FROM control.%I',r.relname) INTO count_value;
        counts_after := counts_after || jsonb_build_object(r.relname,count_value);
    END LOOP;
    FOR r IN SELECT c.relname FROM pg_class c WHERE c.relnamespace=schema_oid AND c.relkind='S'
    LOOP
        EXECUTE format('SELECT jsonb_build_object(''last_value'',last_value,''is_called'',is_called) FROM control.%I',r.relname)
            INTO sequence_state;
        sequence_after := sequence_after || jsonb_build_object(r.relname,sequence_state);
    END LOOP;
    SELECT jsonb_object_agg(c.relname,jsonb_build_object('oid',c.oid,'owner',c.relowner,'acl',c.relacl::text,'kind',c.relkind))
        INTO objects_after FROM pg_class c WHERE c.relnamespace=schema_oid;
    SELECT jsonb_build_object('owner',nspowner,'acl',nspacl::text) INTO namespace_after
        FROM pg_namespace WHERE oid=schema_oid AND nspname='control';
    IF counts_before IS DISTINCT FROM counts_after OR objects_before IS DISTINCT FROM objects_after OR
       sequence_before IS DISTINCT FROM sequence_after OR namespace_before IS DISTINCT FROM namespace_after THEN
        RAISE EXCEPTION 'SCHEMA_RENAME_PRESERVATION_CHECK_FAILED';
    END IF;
    IF to_regnamespace('control649') IS NOT NULL THEN
        RAISE EXCEPTION 'LEGACY_SCHEMA_STILL_PRESENT';
    END IF;
    INSERT INTO _control_schema_rename_receipt VALUES (jsonb_build_object(
        'mode',mode,'schemaOID',schema_oid,'tables',counts_after,'dataModified',false,
        'objectOIDsAndPrivilegesPreserved',true,'sequenceStatesPreserved',true,
        'functionsUpdated',functions_changed,'roleSettingsUpdated',role_settings_changed));
END
$rename$;

SELECT receipt FROM pg_temp._control_schema_rename_receipt;
