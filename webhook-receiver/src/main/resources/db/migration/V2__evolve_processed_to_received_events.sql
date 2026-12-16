LOCK TABLE processed_events IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM processed_events) THEN
        RAISE EXCEPTION 'Refusing V2 schema evolution: legacy processed_events table is non-empty.';
    END IF;
END $$;

ALTER TABLE processed_events
    RENAME TO received_events;

ALTER INDEX processed_events_pkey
    RENAME TO received_events_pkey;

ALTER TABLE received_events
    ALTER COLUMN received_at DROP DEFAULT;

ALTER TABLE received_events
    ADD COLUMN source_service VARCHAR(64) NOT NULL,
    ADD COLUMN aggregate_id   UUID        NOT NULL,
    ADD COLUMN payload_hash   VARCHAR(64) NOT NULL,
    ADD COLUMN occurred_at    TIMESTAMPTZ NOT NULL,
    ADD COLUMN processed_at   TIMESTAMPTZ NULL;

CREATE OR REPLACE FUNCTION enforce_received_event_processed_at()
RETURNS TRIGGER AS $$
DECLARE
    v_processed_at TIMESTAMPTZ;
BEGIN
    SELECT processed_at
    INTO v_processed_at
    FROM received_events
    WHERE event_id = NEW.event_id;

    IF FOUND AND v_processed_at IS NULL THEN
        RAISE EXCEPTION 'received_events.processed_at must not be NULL at commit for event_id %', NEW.event_id;
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE CONSTRAINT TRIGGER trg_received_events_require_processed_at_on_commit
    AFTER INSERT OR UPDATE ON received_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    EXECUTE FUNCTION enforce_received_event_processed_at();

CREATE INDEX idx_received_events_aggregate
    ON received_events (aggregate_id);

CREATE INDEX idx_received_events_type_received_at
    ON received_events (event_type, received_at DESC);
