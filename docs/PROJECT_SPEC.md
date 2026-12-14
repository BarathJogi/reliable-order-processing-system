# Project Specification — Reliable Order Processing System

> **Implementation Status:** Only **Phase 1** (scaffolding, independent PostgreSQL containers, Actuator health, Log4j2, and documentation) is currently reconciled. All domain APIs, security, outbox dispatching, retries, DLQ, and webhook handlers described below represent the **target design** for Phases 2–10 and are **not yet implemented**.

---

## 1. Project Objective and Problem Statement

Modern order-processing backends frequently need to persist transactional business state in a relational database and notify downstream services (fulfillment, billing, notifications, partner webhooks) asynchronously. When a service writes to its database and calls an external HTTP endpoint or message broker in separate operations, partial failures lead to inconsistent state.

The objective of this project is to build a fault-tolerant, auditable Java 21 / Spring Boot 4.2.0 order processing system demonstrating **at-least-once event delivery** and **idempotent downstream consumption** using relational database guarantees rather than distributed 2-phase commit (2PC).

---

## 2. The Dual-Write Problem

A naive implementation attempts to:
1. Commit the order and decrement product stock in PostgreSQL.
2. Send an HTTP webhook (or publish a message) to a downstream service.

Two failure modes break data integrity:
- **Database commit succeeds, downstream call fails / process crashes:** The order exists in `order_db`, stock is decremented, but `webhook-receiver` never receives the event.
- **Downstream call succeeds inside an uncommitted transaction, database commit rolls back:** The receiver acts on a phantom order that does not exist in `order_db`.

---

## 3. Transactional Outbox Solution

This system eliminates dual writes by writing domain changes and integration events inside a **single local ACID transaction** in `order_db`:
1. The `order-service` validates stock, updates `Product.stock_quantity`, creates `Order` and `OrderItem` rows, and inserts an `OutboxEvent` row in the same database transaction.
2. A background dispatcher polls `outbox_events` using row-level locking (`FOR UPDATE SKIP LOCKED` with lease timeouts) to claim events safely across concurrent workers.
3. The dispatcher delivers signed HTTP webhooks to `webhook-receiver`, records delivery attempts, retries transient failures with exponential backoff + jitter, and moves exhausted events to `dead_letter_events`.
4. The `webhook-receiver` verifies the HMAC-SHA256 signature and inserts into `received_events` (keyed by event ID) to guarantee idempotent processing even under duplicate deliveries.

---

## 4. Application Responsibilities

| Application | Port | Database (`host:port`) | Target Responsibilities |
| :--- | :--- | :--- | :--- |
| **`order-service`** | `8080` | `order_db` (`localhost:5432`) | User authentication/JWT, product catalog & stock management, atomic order creation, transactional outbox persistence, concurrent outbox dispatching, retry/backoff scheduling, DLQ management and replay, health monitoring (`/actuator/health`). |
| **`webhook-receiver`** | `8081` | `receiver_db` (`localhost:5433`) | Receiving outbound order webhooks, HMAC-SHA256 signature & timestamp verification, idempotent deduplication via `received_events`, simulated/actual downstream acknowledgment, health monitoring (`/actuator/health`). |

---

## 5. Technology Stack

- **Language:** Java 21 (Eclipse Temurin)
- **Framework:** Spring Boot `4.2.0` (multi-module Maven reactor)
- **Web Layer:** `spring-boot-starter-webmvc`
- **Persistence:** `spring-boot-starter-data-jpa` (Hibernate `ddl-auto=validate`, `open-in-view=false`)
- **Migrations:** `spring-boot-starter-flyway` + `flyway-database-postgresql`
- **Databases:** Two independent `postgres:16-alpine` containers (`order-db` and `receiver-db`)
- **Observability / Health:** `spring-boot-starter-actuator` (`/actuator/health` only in Phase 1)
- **Logging:** `spring-boot-starter-log4j2` (with `spring-boot-starter-logging` excluded)
- **Testing (Planned for Testing Phases):** `spring-boot-starter-test`, with Testcontainers and WireMock deferred to Phase 9

---

## 6. Database Design

### 6.1 Current Unreviewed Artifacts (Preserved from Initial Commit `e1604f9`)
The repository currently holds unreviewed Phase 1 artifacts scheduled for Phase 2 inspection:
- `order-service`: `Inventory`, `Order`, `OutboxEvent`, `OrderStatus`, `OutboxStatus`, and `V1__init_order_outbox_schema.sql` (`inventory`, `orders`, `outbox_events`).
- `webhook-receiver`: `ProcessedEvent` and `V1__init_webhook_schema.sql` (`processed_events`).

### 6.2 Intended Target Domain Model (To Be Reconciled in Phase 2)
- **`order_db` (`order-service`):**
  - `users` (`User`): Registered customers/operators and credentials/roles.
  - `products` (`Product`): Catalog items including `stock_quantity` (non-negative constraint; single-location inventory design replaces the separate `Inventory` table unless justified).
  - `orders` (`Order`): Order header linking to `User`, aggregate totals, and lifecycle status.
  - `order_items` (`OrderItem`): Line items linking `Order` and `Product` with quantity and unit price snapshot.
  - `outbox_events` (`OutboxEvent`): Transactional outbox records with status, retry counters, `next_attempt_at`, and worker lease fields (`locked_by`, `locked_until`).
  - `event_delivery_attempts` (`EventDeliveryAttempt`): Audit trail of each HTTP dispatch attempt (timestamp, HTTP status, latency, error summary).
  - `dead_letter_events` (`DeadLetterEvent`): Permanently failed events moved out of active polling for inspection and manual/API replay.
- **`receiver_db` (`webhook-receiver`):**
  - `received_events` (`ReceivedEvent`): Deduplication log keyed by unique `event_id` (evaluating `ProcessedEvent` as a starting point in Phase 2).

Forward Flyway migrations will be used for schema evolution once migration history is evaluated in Phase 2.

---

## 7. Order and Event Lifecycle (Planned)

1. **Order Creation:** Client submits order -> stock is atomically decremented on `products` -> `orders` + `order_items` + `outbox_events` (`PENDING`) are committed together.
2. **Claiming:** Dispatcher worker locks eligible `PENDING` / due `RETRY` rows with `SELECT ... FOR UPDATE SKIP LOCKED` and stamps `locked_by` and `locked_until`.
3. **Delivery:** Worker sends signed HTTP `POST` to `webhook-receiver` and records an `EventDeliveryAttempt`.
4. **Completion:** On `2xx`, `OutboxEvent` transitions to `DELIVERED` / `SENT`.

---

## 8. Retry and DLQ Behavior (Planned)

- Transient errors (network timeouts, `5xx`, `429`) increment `retry_count` and compute `next_attempt_at` using **exponential backoff with jitter**.
- Non-retryable client errors (`4xx` other than `429`) or events exceeding `max_retries` transition to dead-letter state and create a `DeadLetterEvent` record.
- Operators can inspect and replay DLQ events back into the active outbox in Phase 8.

---

## 9. Idempotency (Planned)

Because at-least-once delivery can emit duplicate webhooks (e.g., worker crash after HTTP `200` before DB commit, or lease expiration during slow downstream response), `webhook-receiver` enforces idempotency at the database boundary:
- Every webhook carries a unique `event_id` (`X-Event-Id` / payload ID).
- `webhook-receiver` records `event_id` in `received_events` with a primary/unique key constraint.
- Duplicate `event_id` deliveries are detected cleanly and acknowledged with `200 OK` without re-executing side effects.

---

## 10. HMAC Webhook Security (Planned)

- `order-service` signs outgoing webhook payloads using **HMAC-SHA256** with a shared secret and includes a signature header (e.g., `X-Webhook-Signature`) and timestamp (`X-Webhook-Timestamp`).
- `webhook-receiver` recomputes the HMAC digest in constant time and rejects invalid signatures (`401`/`403`) or stale timestamps outside the replay window.

---

## 11. Failure Recovery (Planned)

- **Crash during order creation:** PostgreSQL rolls back the entire transaction; no partial order, stock deduction, or outbox row exists.
- **Worker crash after claiming an event:** `locked_until` expires; another worker reclaims the row on a subsequent poll.
- **Worker crash after webhook delivery before DB ack:** Downstream receiver deduplicates via `received_events` when the event is redelivered.

---

## 12. Scope and Non-Goals

### In Scope
- Two Spring Boot services (`order-service`, `webhook-receiver`) with isolated PostgreSQL databases.
- Atomic order + stock + outbox persistence, concurrent `SKIP LOCKED` dispatcher, backoff + jitter, DLQ + replay, HMAC webhook verification, idempotent receiver, and automated test suites.

### Non-Goals
- External message brokers (Kafka, RabbitMQ, SQS) — PostgreSQL acts as the durable outbox store.
- Distributed 2PC / XA transactions across services.
- Multi-warehouse / multi-location inventory allocation (single `Product.stock_quantity` design).
- Frontend UI.
