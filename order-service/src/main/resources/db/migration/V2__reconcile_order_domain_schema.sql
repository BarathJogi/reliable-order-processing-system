LOCK TABLE inventory, orders, outbox_events IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM inventory)
        OR EXISTS (SELECT 1 FROM orders)
        OR EXISTS (SELECT 1 FROM outbox_events) THEN
        RAISE EXCEPTION 'Refusing V2 schema reconciliation: legacy tables (inventory, orders, outbox_events) are non-empty.';
    END IF;
END $$;

CREATE TABLE users (
    id            UUID         PRIMARY KEY,
    full_name     VARCHAR(120) NOT NULL,
    email         VARCHAR(255) NOT NULL,
    password_hash VARCHAR(255) NOT NULL,
    role          VARCHAR(32)  NOT NULL,
    enabled       BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_users_full_name_non_blank CHECK (btrim(full_name) <> ''),
    CONSTRAINT chk_users_role CHECK (role IN ('USER', 'ADMIN'))
);

CREATE UNIQUE INDEX uq_users_email_lower
    ON users (LOWER(email));

CREATE TABLE products (
    id             UUID           PRIMARY KEY,
    sku            VARCHAR(64)    NOT NULL,
    name           VARCHAR(200)   NOT NULL,
    description    TEXT           NULL,
    price          NUMERIC(19, 2) NOT NULL,
    stock_quantity INTEGER        NOT NULL,
    active         BOOLEAN        NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_products_sku UNIQUE (sku),
    CONSTRAINT chk_products_sku_non_blank CHECK (btrim(sku) <> ''),
    CONSTRAINT chk_products_name_non_blank CHECK (btrim(name) <> ''),
    CONSTRAINT chk_products_price_non_negative CHECK (price >= 0),
    CONSTRAINT chk_products_stock_non_negative CHECK (stock_quantity >= 0)
);

CREATE INDEX idx_products_active_created_at
    ON products (created_at DESC)
    WHERE active = TRUE;

ALTER TABLE orders
    DROP CONSTRAINT orders_sku_fkey,
    DROP CONSTRAINT orders_quantity_check;

ALTER TABLE orders
    DROP COLUMN customer_id,
    DROP COLUMN sku,
    DROP COLUMN quantity;

ALTER TABLE orders
    ADD COLUMN user_id         UUID           NOT NULL,
    ADD COLUMN total_amount    NUMERIC(19, 2) NOT NULL,
    ADD COLUMN currency        VARCHAR(3)     NOT NULL DEFAULT 'INR',
    ADD COLUMN idempotency_key VARCHAR(128)   NOT NULL,
    ADD COLUMN request_hash    VARCHAR(64)    NOT NULL,
    ADD COLUMN updated_at      TIMESTAMPTZ    NOT NULL DEFAULT NOW();

ALTER TABLE orders
    ADD CONSTRAINT fk_orders_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE RESTRICT,
    ADD CONSTRAINT chk_orders_status CHECK (status IN ('PLACED')),
    ADD CONSTRAINT chk_orders_total_amount CHECK (total_amount >= 0),
    ADD CONSTRAINT chk_orders_currency CHECK (currency = 'INR'),
    ADD CONSTRAINT chk_orders_idempotency_key_non_blank CHECK (btrim(idempotency_key) <> ''),
    ADD CONSTRAINT uq_orders_user_idempotency_key UNIQUE (user_id, idempotency_key);

CREATE INDEX idx_orders_user_created_at
    ON orders (user_id, created_at DESC);

DROP TABLE inventory;

CREATE TABLE order_items (
    id                    UUID           PRIMARY KEY,
    order_id              UUID           NOT NULL,
    product_id            UUID           NOT NULL,
    product_name_snapshot VARCHAR(200)   NOT NULL,
    sku_snapshot          VARCHAR(64)    NOT NULL,
    unit_price            NUMERIC(19, 2) NOT NULL,
    quantity              INTEGER        NOT NULL,
    line_total            NUMERIC(19, 2) NOT NULL,
    CONSTRAINT fk_order_items_order FOREIGN KEY (order_id) REFERENCES orders (id) ON DELETE RESTRICT,
    CONSTRAINT fk_order_items_product FOREIGN KEY (product_id) REFERENCES products (id) ON DELETE RESTRICT,
    CONSTRAINT uq_order_items_order_product UNIQUE (order_id, product_id),
    CONSTRAINT chk_order_items_unit_price CHECK (unit_price >= 0),
    CONSTRAINT chk_order_items_quantity CHECK (quantity > 0),
    CONSTRAINT chk_order_items_line_total CHECK (line_total >= 0),
    CONSTRAINT chk_order_items_line_total_exact CHECK (line_total = unit_price * quantity)
);

CREATE INDEX idx_order_items_product_id
    ON order_items (product_id);

DROP INDEX idx_outbox_poll;

ALTER TABLE outbox_events
    ALTER COLUMN aggregate_id TYPE UUID USING aggregate_id::uuid;

ALTER TABLE outbox_events
    ADD COLUMN schema_version INTEGER      NOT NULL DEFAULT 1,
    ADD COLUMN delivery_cycle INTEGER      NOT NULL DEFAULT 1,
    ADD COLUMN claim_token    UUID         NULL,
    ADD COLUMN correlation_id VARCHAR(128) NULL,
    ADD COLUMN processed_at   TIMESTAMPTZ  NULL;

ALTER TABLE outbox_events
    ADD CONSTRAINT chk_outbox_status CHECK (status IN ('PENDING', 'IN_PROGRESS', 'PROCESSED', 'DEAD_LETTERED')),
    ADD CONSTRAINT chk_outbox_schema_version CHECK (schema_version > 0),
    ADD CONSTRAINT chk_outbox_retry_budget CHECK (retry_count >= 0 AND max_retries >= 0 AND retry_count <= max_retries),
    ADD CONSTRAINT chk_outbox_delivery_cycle CHECK (delivery_cycle >= 1),
    ADD CONSTRAINT chk_outbox_in_progress_lease CHECK (
        (
            status = 'IN_PROGRESS'
            AND locked_by IS NOT NULL
            AND claim_token IS NOT NULL
            AND locked_until IS NOT NULL
        )
        OR
        (
            status <> 'IN_PROGRESS'
            AND locked_by IS NULL
            AND claim_token IS NULL
            AND locked_until IS NULL
        )
    ),
    ADD CONSTRAINT chk_outbox_processed_at CHECK (
        (status = 'PROCESSED' AND processed_at IS NOT NULL)
        OR
        (status <> 'PROCESSED' AND processed_at IS NULL)
    );

CREATE INDEX idx_outbox_pending_poll
    ON outbox_events (next_attempt_at, created_at)
    WHERE status = 'PENDING';

CREATE INDEX idx_outbox_in_progress_lease
    ON outbox_events (locked_until)
    WHERE status = 'IN_PROGRESS';

CREATE INDEX idx_outbox_aggregate
    ON outbox_events (aggregate_type, aggregate_id);

CREATE TABLE event_delivery_attempts (
    id              UUID         PRIMARY KEY,
    outbox_event_id UUID         NOT NULL,
    delivery_cycle  INTEGER      NOT NULL,
    attempt_number  INTEGER      NOT NULL,
    worker_id       VARCHAR(128) NOT NULL,
    claim_token     UUID         NOT NULL,
    http_status     INTEGER      NULL,
    outcome         VARCHAR(32)  NOT NULL,
    error_message   TEXT         NULL,
    duration_ms     BIGINT       NULL,
    started_at      TIMESTAMPTZ  NOT NULL,
    completed_at    TIMESTAMPTZ  NULL,
    CONSTRAINT fk_delivery_attempts_outbox FOREIGN KEY (outbox_event_id) REFERENCES outbox_events (id) ON DELETE RESTRICT,
    CONSTRAINT uq_delivery_attempts_event_cycle_attempt UNIQUE (outbox_event_id, delivery_cycle, attempt_number),
    CONSTRAINT chk_attempt_delivery_cycle CHECK (delivery_cycle >= 1),
    CONSTRAINT chk_attempt_number CHECK (attempt_number >= 1),
    CONSTRAINT chk_attempt_http_status CHECK (http_status IS NULL OR (http_status BETWEEN 100 AND 599)),
    CONSTRAINT chk_attempt_outcome CHECK (outcome IN ('STARTED', 'SUCCESS', 'RETRYABLE_FAILURE', 'PERMANENT_FAILURE', 'ABANDONED')),
    CONSTRAINT chk_attempt_lifecycle_fields CHECK (
        (outcome = 'STARTED' AND completed_at IS NULL AND duration_ms IS NULL)
        OR
        (outcome <> 'STARTED' AND completed_at IS NOT NULL AND duration_ms IS NOT NULL AND duration_ms >= 0 AND completed_at >= started_at)
    )
);

CREATE TABLE dead_letter_events (
    id               UUID        PRIMARY KEY,
    outbox_event_id  UUID        NOT NULL,
    delivery_cycle   INTEGER     NOT NULL,
    failure_reason   TEXT        NOT NULL,
    total_attempts   INTEGER     NOT NULL,
    status           VARCHAR(32) NOT NULL,
    dead_lettered_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    replayed_at      TIMESTAMPTZ NULL,
    CONSTRAINT fk_dead_letter_outbox FOREIGN KEY (outbox_event_id) REFERENCES outbox_events (id) ON DELETE RESTRICT,
    CONSTRAINT uq_dead_letter_event_cycle UNIQUE (outbox_event_id, delivery_cycle),
    CONSTRAINT chk_dead_letter_delivery_cycle CHECK (delivery_cycle >= 1),
    CONSTRAINT chk_dead_letter_total_attempts CHECK (total_attempts >= 1),
    CONSTRAINT chk_dead_letter_status CHECK (status IN ('OPEN', 'REPLAYED')),
    CONSTRAINT chk_dead_letter_replayed_at CHECK (
        (status = 'OPEN' AND replayed_at IS NULL)
        OR
        (status = 'REPLAYED' AND replayed_at IS NOT NULL)
    )
);

CREATE INDEX idx_dead_letter_status_time
    ON dead_letter_events (status, dead_lettered_at DESC);
