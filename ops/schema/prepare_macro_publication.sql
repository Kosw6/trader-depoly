-- 기존 public 조회 뷰를 유지하고 실제 저장 영역과 수집 제어를 분리한다.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='30s';
DO $publish$
DECLARE storage text; name text; seq text; kind "char"; top_id bigint; default_value text;
BEGIN
    SELECT c.relkind INTO kind FROM pg_class c WHERE c.oid='public.macro_series'::regclass;
    IF kind IN ('r','p') THEN storage := 'public';
    ELSIF kind='v' AND pg_get_viewdef('public.macro_series'::regclass,true) LIKE '%FROM source_local.macro_series%' THEN
        storage := 'source_local';
    ELSE RAISE EXCEPTION 'UNSUPPORTED_PUBLIC_MACRO_STORAGE'; END IF;
    -- 통합 DB의 수입 원본 표에는 기존 ID만 있고 자동 생성 기본값이 없다.
    -- 기존 행/ID를 바꾸지 않고 새 적재에 사용할 시퀀스만 준비한다.
    FOREACH name IN ARRAY ARRAY['macro_series','macro_release','macro_observation','macro_observation_vintage','source_object','record_lineage'] LOOP
        SELECT column_default INTO default_value FROM information_schema.columns
            WHERE table_schema=storage AND table_name=name AND column_name='id';
        IF default_value IS NULL THEN
            EXECUTE format('LOCK TABLE %I.%I IN SHARE ROW EXCLUSIVE MODE',storage,name);
            seq := format('%I.%I',storage,name||'_publication_id_seq');
            EXECUTE format('CREATE SEQUENCE IF NOT EXISTS %s',seq);
            EXECUTE format('SELECT COALESCE(max(id),0)+1 FROM %I.%I',storage,name) INTO top_id;
            PERFORM setval(seq::regclass,top_id,false);
            EXECUTE format('ALTER SEQUENCE %s OWNED BY %I.%I.id',seq,storage,name);
            EXECUTE format('ALTER TABLE %I.%I ALTER COLUMN id SET DEFAULT nextval(%L::regclass)',storage,name,seq);
        END IF;
    END LOOP;
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.source_object_origin (
        origin_schema text NOT NULL, origin_source_object_id bigint NOT NULL,
        source_object_id bigint NOT NULL REFERENCES %I.source_object(id) ON DELETE RESTRICT,
        origin_job_id bigint, origin_job_item_id bigint,
        created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY(origin_schema,origin_source_object_id), UNIQUE(source_object_id))',storage);
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.macro_observation_status (
        id bigserial PRIMARY KEY, series_id bigint NOT NULL REFERENCES %I.macro_series(id) ON DELETE CASCADE,
        reference_period varchar(20) NOT NULL, period_code varchar(10) NOT NULL, period_name varchar(30),
        status varchar(30) NOT NULL CHECK(status IN (''PROVIDER_UNAVAILABLE'',''NON_NUMERIC'')),
        reason_code varchar(100),reason_message text,raw_value text,footnotes jsonb,raw_object_uri text,
        content_hash char(64) NOT NULL,collected_at timestamptz NOT NULL,
        UNIQUE(series_id,reference_period,status))',storage);
    EXECUTE format('INSERT INTO %I.macro_series
        (provider,external_series_id,name,category,frequency,unit,seasonal_adjustment,country_code)
        SELECT provider,external_series_id,name,category,frequency,unit,seasonal_adjustment,country_code
        FROM control.macro_series WHERE provider=''FRED''
        ON CONFLICT(provider,external_series_id) DO NOTHING',storage);
    IF EXISTS (SELECT 1 FROM control.macro_series c JOIN public.macro_series p USING(provider,external_series_id)
        WHERE c.provider='FRED' AND (c.frequency IS DISTINCT FROM p.frequency OR c.unit IS DISTINCT FROM p.unit
        OR c.country_code IS DISTINCT FROM p.country_code)) THEN
        RAISE EXCEPTION 'MACRO_CATALOG_SEMANTICS_CONFLICT';
    END IF;
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO trader_control649',storage);
    FOREACH name IN ARRAY ARRAY['macro_series','macro_release','macro_observation','macro_observation_vintage','source_object','record_lineage'] LOOP
        EXECUTE format('GRANT SELECT,INSERT,UPDATE ON %I.%I TO trader_control649',storage,name);
        seq := pg_get_serial_sequence(format('%I.%I',storage,name),'id');
        IF seq IS NOT NULL THEN EXECUTE format('GRANT USAGE,SELECT ON SEQUENCE %s TO trader_control649',seq); END IF;
        -- 수입본에 예전 시퀀스의 소유 관계가 남아 있어도 새 기본값의 권한을 보장한다.
        seq := format('%I.%I',storage,name||'_publication_id_seq');
        IF to_regclass(seq) IS NOT NULL THEN
            EXECUTE format('GRANT USAGE,SELECT ON SEQUENCE %s TO trader_control649',seq);
        END IF;
    END LOOP;
    GRANT SELECT,INSERT,UPDATE ON public.macro_observation_status TO trader_control649;
    GRANT SELECT,INSERT ON public.source_object_origin TO trader_control649;
    seq := pg_get_serial_sequence('public.macro_observation_status','id');
    IF seq IS NOT NULL THEN EXECUTE format('GRANT USAGE,SELECT ON SEQUENCE %s TO trader_control649',seq); END IF;
END $publish$;
-- 관리자는 실제 저장 표에 쓰고 public 조회 뷰로 재고를 확인한다.
GRANT SELECT ON public.macro_series,public.macro_release,public.macro_observation,
    public.macro_observation_vintage TO trader_control649;
-- 기존 애플리케이션 영역의 미제공 상태도 읽기 경로를 통일한다. 원본 행은 보존한다.
DO $legacy_status$
BEGIN
    IF to_regclass('application.macro_observation_status') IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM application.macro_observation_status a
            LEFT JOIN public.macro_series s ON s.id=a.series_id WHERE s.id IS NULL) THEN
            RAISE EXCEPTION 'LEGACY_MACRO_STATUS_SERIES_NOT_FOUND';
        END IF;
        INSERT INTO public.macro_observation_status
            (series_id,reference_period,period_code,period_name,status,reason_code,reason_message,
             raw_value,footnotes,raw_object_uri,content_hash,collected_at)
        SELECT series_id,reference_period,period_code,period_name,status,reason_code,reason_message,
               raw_value,footnotes,raw_object_uri,content_hash,collected_at
        FROM application.macro_observation_status
        ON CONFLICT(series_id,reference_period,status) DO NOTHING;
        IF EXISTS (SELECT 1 FROM application.macro_observation_status a
            JOIN public.macro_observation_status p USING(series_id,reference_period,status)
            WHERE p.content_hash IS DISTINCT FROM a.content_hash) THEN
            RAISE EXCEPTION 'LEGACY_MACRO_STATUS_CONTENT_CONFLICT';
        END IF;
    END IF;
END $legacy_status$;
COMMENT ON TABLE public.source_object_origin IS '정제 데이터 출처와 원래 수집 작업의 ID 연결. 작업 실행 이력은 control에 보존한다.';
COMMIT;
