-- 기존 control 격리 규칙에 FRED 토픽 한 쌍만 추가한다.
-- 소유자와 기존 함수 권한, 기존 데이터는 유지한다.
BEGIN;
SET LOCAL lock_timeout='5s';
CREATE OR REPLACE FUNCTION control.isolated_outbox_topic649()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
 IF NEW.topic IN ('trader.raw.kis.ready','trader.raw.bls.ready','trader.raw.sec.ready','trader.raw.news.ready','trader.raw.fred.ready') THEN NEW.topic:=NEW.topic||'649'; END IF;
 IF NEW.topic NOT IN ('trader.jobs.events649','trader.raw.kis.ready649','trader.raw.bls.ready649','trader.raw.sec.ready649','trader.raw.news.ready649','trader.raw.fred.ready649','trader.raw.coordinated.ready649','trader.raw.coordinated.news.ready649') THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='unexpected isolated control topic'; END IF;
 RETURN NEW;
END $function$
;
COMMIT;
