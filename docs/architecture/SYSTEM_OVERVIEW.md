# System Overview

> **Note:** Phase 1 currently provides the multi-module Spring Boot `4.2.0` scaffolding, two PostgreSQL 16 containers, Actuator health checks, Log4j2 logging, and unreviewed `V1` artifacts. The transactional flows and webhook pipeline shown below describe the **target architecture** across Phases 2–10.

---

## 1. Overall System Architecture

The system consists of two independently deployable Spring Boot `4.2.0` applications backed by two isolated PostgreSQL 16 databases (database-per-service pattern):

```mermaid
flowchart LR
    Client["Client / API Consumer"] -->|HTTP + JWT| OrderSvc["order-service (port 8080)"]
    OrderSvc -->|JDBC :5432| OrderDB[("order_db\nPostgreSQL 16")]
    OrderSvc -->|"Outbox Dispatcher\n(HTTP POST + HMAC-SHA256)"| WebhookSvc["webhook-receiver (port 8081)"]
    WebhookSvc -->|JDBC :5433| ReceiverDB[("receiver_db\nPostgreSQL 16")]
```

---

## 2. Application Boundaries & Databases

- **`order-service` (`com.barathjogi.orderservice`, port `8080`)**
  - Owns `order_db` on host port `5432` (Docker service `order-db`, persistent volume `order_db_data`).
  - Responsible for user auth, product stock, order placement, transactional outbox storage, background dispatching, retries, and DLQ replay.
- **`webhook-receiver` (`com.barathjogi.webhookreceiver`, port `8081`)**
  - Owns `receiver_db` on host port `5433` (Docker service `receiver-db`, persistent volume `receiver_db_data`).
  - Responsible for verifying incoming HMAC-SHA256 webhook signatures and ensuring idempotent event ingestion.
- **Strict isolation:** Neither application reads or writes the other service's PostgreSQL database. All cross-service state propagation occurs via signed HTTP webhooks.

---

## 3. Order Placement & Transactional Outbox Flow (Target Design)

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant OS as order-service
    participant DB as order_db (PostgreSQL)

    C->>OS: POST /api/orders (JWT)
    OS->>DB: BEGIN TRANSACTION
    OS->>DB: Decrement Product.stock_quantity (CHECK >= 0)
    OS->>DB: INSERT INTO orders & order_items
    OS->>DB: INSERT INTO outbox_events (status = PENDING)
    OS->>DB: COMMIT TRANSACTION
    OS-->>C: 201 Created (Order ID)
```

Because order creation, stock reservation, and outbox event persistence share one local PostgreSQL transaction, either all three succeed or all three roll back together.

---

## 4. Webhook Delivery, Retry & DLQ Flow (Target Design)

```mermaid
sequenceDiagram
    autonumber
    participant W as Outbox Worker (order-service)
    participant ODB as order_db
    participant WR as webhook-receiver
    participant RDB as receiver_db

    W->>ODB: SELECT ... FOR UPDATE SKIP LOCKED (set locked_by, locked_until)
    W->>WR: POST /webhooks/orders (X-Event-Id, X-Webhook-Timestamp, X-Webhook-Signature)
    WR->>WR: Verify HMAC-SHA256 & timestamp window
    WR->>RDB: INSERT INTO received_events (ON CONFLICT DO NOTHING / unique PK)
    alt First delivery
        RDB-->>WR: Inserted
        WR-->>W: 200 OK
    else Duplicate delivery
        RDB-->>WR: Conflict detected (already processed)
        WR-->>W: 200 OK (idempotent no-op)
    end
    alt Delivery succeeded (2xx)
        W->>ODB: Record EventDeliveryAttempt + mark OutboxEvent SENT
    else Retryable failure (timeout / 5xx / 429)
        W->>ODB: Record EventDeliveryAttempt + increment retry_count + exponential backoff w/ jitter
    else Retries exhausted or non-retryable 4xx
        W->>ODB: Move to dead_letter_events + mark OutboxEvent DEAD_LETTER
    end
```

---

## 5. Failure Recovery Flow (Target Design)

1. **Application crash during `POST /api/orders`:** PostgreSQL rolls back uncommitted changes; no orphaned outbox event or stock leak occurs.
2. **Dispatcher crash after claiming row:** The row's `locked_until` lease expires; another worker reclaims the row on a subsequent poll using `FOR UPDATE SKIP LOCKED` and lease-expiry criteria.
3. **Dispatcher crash after HTTP `200 OK` before updating `order_db`:** Another worker re-delivers the webhook; `webhook-receiver` detects the existing `event_id` in `received_events` and returns `200 OK` without duplicating downstream side effects.
4. **Downstream outage beyond `max_retries`:** Events are isolated in `dead_letter_events` so they do not starve healthy traffic, and can be replayed via admin tooling in Phase 8 once the receiver recovers.
