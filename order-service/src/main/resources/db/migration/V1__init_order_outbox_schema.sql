CREATE TABLE inventory (
    sku           VARCHAR(64) PRIMARY KEY,
    available_qty INTEGER     NOT NULL,
    reserved_qty  INTEGER     NOT NULL,
    version       BIGINT      NOT NULL DEFAULT 0,
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_inventory_available_qty_non_negative CHECK (available_qty >= 0),
    CONSTRAINT chk_inventory_reserved_qty_non_negative CHECK (reserved_qty >= 0)
);

CREATE TABLE orders (
    id          UUID        PRIMARY KEY,
    customer_id VARCHAR(64) NOT NULL,
    sku         VARCHAR(64) NOT NULL REFERENCES inventory (sku),
    quantity    INTEGER     NOT NULL CHECK (quantity > 0),
    status      VARCHAR(32) NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE outbox_events (
    id              UUID         PRIMARY KEY,
    aggregate_type  VARCHAR(64)  NOT NULL,
    aggregate_id    VARCHAR(64)  NOT NULL,
    event_type      VARCHAR(128) NOT NULL,
    payload         JSONB        NOT NULL,
    status          VARCHAR(32)  NOT NULL,
    retry_count     INTEGER      NOT NULL DEFAULT 0,
    max_retries     INTEGER      NOT NULL DEFAULT 5,
    next_attempt_at TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    locked_by       VARCHAR(128),
    locked_until    TIMESTAMPTZ,
    last_error      TEXT,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_outbox_poll
    ON outbox_events (status, next_attempt_at, locked_until);
