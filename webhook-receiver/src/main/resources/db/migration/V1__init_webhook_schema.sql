CREATE TABLE processed_events (
    event_id    UUID         PRIMARY KEY,
    event_type  VARCHAR(128) NOT NULL,
    payload     JSONB        NOT NULL,
    received_at TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
