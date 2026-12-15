# Phase 2.2 — Final Database Schema Design

> **Phase Status:** Final revised design specification (`feat/phase2-database-design`). No Java entities, Flyway V2 migrations, Maven/application configs, or live PostgreSQL schemas have been modified yet.

---

## 1. Design Objectives

1. Reconcile the unreviewed `V1` Phase 1 schemas with the target domain model across `order-service` (`order_db`) and `webhook-receiver` (`receiver_db`).
2. Eliminate single-SKU order coupling by introducing `User`, `Product` (owning `stock_quantity`), `Order`, and `OrderItem` with immutable product/price snapshots and exact line-total monetary constraints.
3. Enforce atomic conditional stock reservation (`UPDATE products ... WHERE active = TRUE AND stock_quantity >= :qty RETURNING ...`) rather than optimistic/pessimistic entity-lock retries.
4. Strengthen the transactional outbox (`outbox_events`) with worker-pull capacity-safe claiming, `clock_timestamp()` operational time semantics, lease fencing (`claim_token`), delivery cycle tracking (`delivery_cycle`), atomic DLQ replay, and consistent parent-first locking (`OutboxEvent` first, child table second).
5. Evolve `webhook-receiver`'s `processed_events` into `received_events` with separate business occurrence time (`occurred_at`), true post-side-effect completion timestamp (`processed_at`), RFC 8785 JCS canonical payload hashing (`payload_hash`) with strict duplicate-key rejection, and atomic transactional deduplication.
6. Standardize Jackson 3 JSONB mapping (`tools.jackson.databind.JsonNode` + `org.hibernate.type.format.jackson.Jackson3JsonFormatMapper`), and preserve `V1` Flyway checksum immutability via guarded forward-only `V2` migrations.

---

## 2. Final Database Architecture

| Service | Package | Database | Target Tables |
| :--- | :--- | :--- | :--- |
| **`order-service`** | `com.barathjogi.orderservice` | `order_db` | `users`, `products`, `orders`, `order_items`, `outbox_events`, `event_delivery_attempts`, `dead_letter_events` |
| **`webhook-receiver`** | `com.barathjogi.webhookreceiver` | `receiver_db` | `received_events` |

- `order_db` and `receiver_db` remain strictly isolated PostgreSQL 16 databases with zero cross-database foreign keys or shared tables.
- Hibernate uses `spring.jpa.hibernate.ddl-auto=validate`, `spring.jpa.open-in-view=false`, and explicit `hibernate.type.json_format_mapper: org.hibernate.type.format.jackson.Jackson3JsonFormatMapper`.

---

## 3. Data Dictionary & Java/SQL Type Mappings

### 3.1 `order_db` — `users` (`User`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `fullName` | `String` | `full_name` | `VARCHAR(120)` | `NOT NULL` | — | `CHECK (btrim(full_name) <> '')` |
| `email` | `String` | `email` | `VARCHAR(255)` | `NOT NULL` | — | Normalized (trimmed + lowercase) before persistence; unique via `uq_users_email_lower` on `LOWER(email)` |
| `passwordHash` | `String` | `password_hash` | `VARCHAR(255)` | `NOT NULL` | — | BCrypt hash storage |
| `role` | `Role` | `role` | `VARCHAR(32)` | `NOT NULL` | — | `CHECK (role IN ('USER', 'ADMIN'))` |
| `enabled` | `boolean` | `enabled` | `BOOLEAN` | `NOT NULL` | `TRUE` | Primitive `boolean`; account active flag |
| `createdAt` | `Instant` | `created_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Immutable creation timestamp |
| `updatedAt` | `Instant` | `updated_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Last modification timestamp |

---

### 3.2 `order_db` — `products` (`Product`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `sku` | `String` | `sku` | `VARCHAR(64)` | `NOT NULL` | — | `UNIQUE (sku)` (`uq_products_sku`), `CHECK (btrim(sku) <> '')` |
| `name` | `String` | `name` | `VARCHAR(200)` | `NOT NULL` | — | `CHECK (btrim(name) <> '')` |
| `description` | `String` | `description` | `TEXT` | `NULL` | — | Optional product description |
| `price` | `BigDecimal` | `price` | `NUMERIC(19,2)` | `NOT NULL` | — | `CHECK (price >= 0)` (currency: `INR`) |
| `stockQuantity` | `Integer` | `stock_quantity` | `INTEGER` | `NOT NULL` | — | `CHECK (stock_quantity >= 0)` |
| `active` | `boolean` | `active` | `BOOLEAN` | `NOT NULL` | `TRUE` | Primitive `boolean`; soft deactivation flag |
| `createdAt` | `Instant` | `created_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Immutable creation timestamp |
| `updatedAt` | `Instant` | `updated_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Last modification timestamp |

#### Atomic Stock Reservation & Price Snapshot Consistency
- `Product` does **not** use `@Version` optimistic locking or a separate `Inventory` entity.
- Inside the order placement transaction, stock deduction executes an atomic conditional PostgreSQL update using `UPDATE ... RETURNING`:
  ```sql
  UPDATE products
  SET stock_quantity = stock_quantity - :qty,
      updated_at     = NOW()
  WHERE id = :productId
    AND active = TRUE
    AND stock_quantity >= :qty
  RETURNING id, sku, name, price, stock_quantity;
  ```
- PostgreSQL acquires an exclusive row-level lock on the matched `products` row during `UPDATE ... RETURNING`, serializing concurrent deductions cleanly, preventing negative stock, and returning the exact `sku`, `name`, and `price` corresponding to the reserved product row.
- Multi-item orders process product IDs in deterministic ascending `productId` order (matching request normalization) to avoid row-lock inversions across products.

---

### 3.3 `order_db` — `orders` (`Order`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `user` | `User` | `user_id` | `UUID` | `NOT NULL` | — | `FK -> users(id) ON DELETE RESTRICT` |
| `status` | `OrderStatus` | `status` | `VARCHAR(32)` | `NOT NULL` | — | `chk_orders_status`: `CHECK (status IN ('PLACED'))`; no DB default (`PLACED` supplied explicitly by app) |
| `totalAmount` | `BigDecimal` | `total_amount` | `NUMERIC(19,2)` | `NOT NULL` | — | `CHECK (total_amount >= 0)` |
| `currency` | `String` | `currency` | `VARCHAR(3)` | `NOT NULL` | `'INR'` | `chk_orders_currency`: `CHECK (currency = 'INR')` |
| `idempotencyKey` | `String` | `idempotency_key` | `VARCHAR(128)` | `NOT NULL` | — | `CHECK (btrim(idempotency_key) <> '')`; unique with `user_id` (`uq_orders_user_idempotency_key`) |
| `requestHash` | `String` | `request_hash` | `VARCHAR(64)` | `NOT NULL` | — | SHA-256 hex digest of normalized client-intent order request |
| `createdAt` | `Instant` | `created_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Immutable creation timestamp |
| `updatedAt` | `Instant` | `updated_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Last modification timestamp |

#### Order Status, INR Currency & Monetary Total Consistency
- Initial `OrderStatus` contains **only `PLACED`** (`CANCELLED` and `FULFILLED` workflows belong to later phases). `orders.status` has no database `DEFAULT`; the application explicitly assigns `OrderStatus.PLACED` when creating an order.
- `Order.status` remains strictly independent of `OutboxEvent.status`.
- The system is **INR-only**: `orders.currency` enforces `chk_orders_currency` (`CHECK (currency = 'INR')`) with `DEFAULT 'INR'`, and outgoing order event payloads use `"INR"` consistently. No multi-currency conversion is supported.
- `orders.total_amount` must always equal `SUM(order_items.line_total)` for that order. Because SQL/PostgreSQL `CHECK` constraints cannot aggregate across child table rows, this invariant is enforced atomically inside the order-placement `@Transactional` boundary using exact `BigDecimal` summation with scale `2` (`RoundingMode.UNNECESSARY`), maintained by the post-placement immutability policy below, and verified through integration tests.

#### Order Idempotency, Advisory Lock Protocol, `requestHash` & Defensive Fallback
- **`requestHash` scope (client intent only):** `requestHash` hashes **normalized client-controlled intent only** — normalized product IDs, normalized quantities, and any other semantically relevant client-controlled request fields. Server-derived values (`product.price`, `product.name`, `product.sku`, `product.stockQuantity`) are **excluded** from `requestHash` so catalog updates between retries of the same idempotency key never cause false hash mismatches.
- **Normalization & hashing steps:**
  1. Validate `idempotencyKey`, all `productId` values, and item quantities (`quantity > 0`, non-empty item list).
  2. Aggregate duplicate `productId` entries by summing quantities.
  3. Reject integer quantity overflow (`Math.addExact`) and invalid bounds.
  4. Sort normalized items deterministically by `productId`.
  5. Serialize normalized client intent using RFC 8785 JCS canonical JSON.
  6. Compute lowercase SHA-256 hex digest (`64` chars) as `requestHash`.
- **Why pre-lookup + unique constraint alone fails under concurrency:** Without serialization on `(user_id, idempotency_key)`, two concurrent identical requests for the last stock unit can both read `orders` (neither sees a row), wait on the `products` row lock, and then the losing request fails its conditional stock update (`0` rows updated) and erroneously returns insufficient stock instead of replaying the winning order.
- **Mandatory PostgreSQL transaction-level advisory lock protocol (`READ COMMITTED`):**
  1. Normalize the request and calculate `requestHash` before opening the database transaction.
  2. Begin the order-placement transaction with explicit **`READ COMMITTED`** isolation (so after waiting on the advisory lock, queries see rows committed by the lock predecessor; do **not** use `REPEATABLE READ`).
  3. **Before** querying `orders` or acquiring any product row locks (`UPDATE products ...`), acquire:
     ```sql
     SELECT pg_advisory_xact_lock(:idempotencyLockKey);
     ```
     **Lock-ordering rule:** Never acquire `pg_advisory_xact_lock` after product row locks.
  4. Derive `:idempotencyLockKey` deterministically from an unambiguous encoding of `(user_id, idempotency_key)` using a stable 64-bit hash (e.g., SHA-256 over `"order-idempotency:" || user_id || ":" || octet_length(key) || ":" || key_utf8_bytes`, reading the first 8 bytes big-endian as a signed 64-bit `bigint`/`long`). Every order-placement path and every `order-service` instance must use the exact same key derivation and acquire this lock before the idempotency lookup.
  5. **After** acquiring the advisory lock, query `orders` for `(user_id, idempotency_key)`:
     - If found and `existing.requestHash` matches: return the previously created order **without** reserving stock.
     - If found and `existing.requestHash` differs: reject with `409 Conflict` **without** reserving stock.
  6. If no order exists: reserve stock in ascending `productId` order (`UPDATE products ... RETURNING ...`), insert `Order`, `OrderItem`s, and `OutboxEvent`, and commit.
  7. PostgreSQL releases `pg_advisory_xact_lock` automatically when the transaction commits or rolls back.
- **Hash collisions & defensive unique-constraint fallback:**
  - A 64-bit advisory-lock hash collision between two unrelated `(user_id, idempotency_key)` pairs can cause unnecessary temporary serialization of those unrelated requests, **never** incorrect behavior, because `uq_orders_user_idempotency_key` (`UNIQUE (user_id, idempotency_key)`) remains authoritative in PostgreSQL.
  - Retain `uq_orders_user_idempotency_key` as the final database safeguard, and retain full transaction rollback (including stock decrements) plus post-rollback lookup in a fresh transaction boundary as defensive handling if any unexpected code path bypasses or fails to acquire the advisory lock. Never continue inside an aborted PostgreSQL transaction after a unique-key violation (`23505`).

---

### 3.4 `order_db` — `order_items` (`OrderItem`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `order` | `Order` | `order_id` | `UUID` | `NOT NULL` | — | `FK -> orders(id) ON DELETE RESTRICT` |
| `product` | `Product` | `product_id` | `UUID` | `NOT NULL` | — | `FK -> products(id) ON DELETE RESTRICT` |
| `productNameSnapshot` | `String` | `product_name_snapshot` | `VARCHAR(200)` | `NOT NULL` | — | Product name snapshot at reservation time |
| `skuSnapshot` | `String` | `sku_snapshot` | `VARCHAR(64)` | `NOT NULL` | — | Product SKU snapshot at reservation time |
| `unitPrice` | `BigDecimal` | `unit_price` | `NUMERIC(19,2)` | `NOT NULL` | — | `CHECK (unit_price >= 0)` |
| `quantity` | `Integer` | `quantity` | `INTEGER` | `NOT NULL` | — | `CHECK (quantity > 0)` |
| `lineTotal` | `BigDecimal` | `line_total` | `NUMERIC(19,2)` | `NOT NULL` | — | `CHECK (line_total >= 0)` and `CHECK (line_total = unit_price * quantity)` |

- Constraints:
  - `uq_order_items_order_product`: `UNIQUE (order_id, product_id)` (enforces pre-persistence aggregation of duplicate product IDs).
  - `chk_order_items_line_total_exact`: `CHECK (line_total = unit_price * quantity)`.
- Java computes `unitPrice.setScale(2, RoundingMode.UNNECESSARY).multiply(BigDecimal.valueOf(quantity)).setScale(2, RoundingMode.UNNECESSARY)` so application values always satisfy PostgreSQL `NUMERIC(19,2)` equality.

#### Immutability Policy for Placed Orders and `order_items`
- Once an `Order` (`PLACED`) and its `OrderItem` rows are persisted, `productNameSnapshot`, `skuSnapshot`, `unitPrice`, `quantity`, and `lineTotal` are immutable historical snapshots and must never be modified after order placement.
- Placed `OrderItem` rows must never be updated or deleted through normal application operations, and `orders.total_amount` remains consistent with the sum of its order-item line totals through the application service boundary.
- **Application-level enforcement:**
  - `OrderItem` exposes no mutators/setters for snapshot, pricing, quantity, or foreign-key fields.
  - Snapshot, pricing, quantity, line-total, and FK fields use `@Column(..., updatable = false)`.
  - Service/API layers provide no update or delete methods for placed `OrderItem` rows, and `Order -> OrderItem` associations must not use `orphanRemoval = true` or delete cascades.
- **Database boundary clarification (honest guarantee scope):**
  - `ON DELETE RESTRICT` on `order_items.order_id -> orders(id)` and `order_items.product_id -> products(id)` protects referenced `orders` and `products` parent rows from deletion while `order_items` exist — it does **not** prevent direct SQL `DELETE` of a child `order_items` row.
  - `@Column(updatable = false)` prevents Hibernate-managed updates — it does **not** prohibit direct out-of-band SQL `UPDATE` or `DELETE` statements.
  - Thus, immutability is enforced across all normal application operations rather than as an absolute database-level block against arbitrary SQL. Adding a PostgreSQL `BEFORE UPDATE OR DELETE ON order_items` trigger remains an optional future strengthening, not part of the current implementation.

---

### 3.5 `order_db` — `outbox_events` (`OutboxEvent`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `aggregateType` | `String` | `aggregate_type` | `VARCHAR(64)` | `NOT NULL` | — | Logical aggregate name (e.g., `ORDER`) |
| `aggregateId` | `UUID` | `aggregate_id` | `UUID` | `NOT NULL` | — | Logical aggregate UUID (`orders.id`) |
| `eventType` | `String` | `event_type` | `VARCHAR(128)` | `NOT NULL` | — | e.g., `ORDER_PLACED` |
| `payload` | `tools.jackson.databind.JsonNode` | `payload` | `JSONB` | `NOT NULL` | — | `@JdbcTypeCode(SqlTypes.JSON)`; contains immutable `occurredAt` and canonical decimal-string monetary fields |
| `schemaVersion` | `Integer` | `schema_version` | `INTEGER` | `NOT NULL` | `1` | `CHECK (schema_version > 0)` |
| `status` | `OutboxStatus` | `status` | `VARCHAR(32)` | `NOT NULL` | — | `chk_outbox_status`: `CHECK (status IN ('PENDING', 'IN_PROGRESS', 'PROCESSED', 'DEAD_LETTERED'))` |
| `retryCount` | `Integer` | `retry_count` | `INTEGER` | `NOT NULL` | `0` | `CHECK (retry_count >= 0)` |
| `maxRetries` | `Integer` | `max_retries` | `INTEGER` | `NOT NULL` | `5` | `CHECK (max_retries >= 0)` and `CHECK (retry_count <= max_retries)` |
| `nextAttemptAt` | `Instant` | `next_attempt_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Preserved V1 column name; operational retries/replays schedule using `clock_timestamp()` |
| `deliveryCycle` | `Integer` | `delivery_cycle` | `INTEGER` | `NOT NULL` | `1` | `CHECK (delivery_cycle >= 1)` |
| `lockedBy` | `String` | `locked_by` | `VARCHAR(128)` | `NULL` | — | Preserved V1 column name |
| `claimToken` | `UUID` | `claim_token` | `UUID` | `NULL` | — | Per-claim fencing token |
| `lockedUntil` | `Instant` | `locked_until` | `TIMESTAMPTZ` | `NULL` | — | Preserved V1 column name |
| `lastError` | `String` | `last_error` | `TEXT` | `NULL` | — | Last recorded delivery error |
| `correlationId` | `String` | `correlation_id` | `VARCHAR(128)` | `NULL` | — | Request/trace correlation ID |
| `processedAt` | `Instant` | `processed_at` | `TIMESTAMPTZ` | `NULL` | — | Populated via `clock_timestamp()` when `status = 'PROCESSED'`; `NULL` otherwise |
| `createdAt` | `Instant` | `created_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Immutable creation timestamp |
| `updatedAt` | `Instant` | `updated_at` | `TIMESTAMPTZ` | `NOT NULL` | `NOW()` | Last modification timestamp |

- Cross-column `CHECK` invariants:
  - `chk_outbox_retry_budget`:
    ```sql
    CHECK (retry_count >= 0 AND max_retries >= 0 AND retry_count <= max_retries)
    ```
  - `chk_outbox_in_progress_lease`:
    ```sql
    CHECK (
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
    )
    ```
  - `chk_outbox_processed_at`:
    ```sql
    CHECK (
        (status = 'PROCESSED' AND processed_at IS NOT NULL)
        OR
        (status <> 'PROCESSED' AND processed_at IS NULL)
    )
    ```

---

### 3.6 `order_db` — `event_delivery_attempts` (`EventDeliveryAttempt`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `outboxEventId` | `UUID` | `outbox_event_id` | `UUID` | `NOT NULL` | — | `FK -> outbox_events(id) ON DELETE RESTRICT` |
| `deliveryCycle` | `Integer` | `delivery_cycle` | `INTEGER` | `NOT NULL` | — | `CHECK (delivery_cycle >= 1)` |
| `attemptNumber` | `Integer` | `attempt_number` | `INTEGER` | `NOT NULL` | — | `CHECK (attempt_number >= 1)` (`attempt_number = retry_count + 1` in cycle) |
| `workerId` | `String` | `worker_id` | `VARCHAR(128)` | `NOT NULL` | — | Worker identity executing the attempt |
| `claimToken` | `UUID` | `claim_token` | `UUID` | `NOT NULL` | — | Fencing token used for this attempt |
| `httpStatus` | `Integer` | `http_status` | `INTEGER` | `NULL` | — | Null while `STARTED` or on connect/timeout errors; `CHECK (http_status IS NULL OR (http_status BETWEEN 100 AND 599))` |
| `outcome` | `DeliveryOutcome` | `outcome` | `VARCHAR(32)` | `NOT NULL` | — | Initially `STARTED`; `CHECK (outcome IN ('STARTED', 'SUCCESS', 'RETRYABLE_FAILURE', 'PERMANENT_FAILURE', 'ABANDONED'))` |
| `errorMessage` | `String` | `error_message` | `TEXT` | `NULL` | — | Diagnostic error message on failure/abandonment |
| `durationMs` | `Long` | `duration_ms` | `BIGINT` | `NULL` | — | `NULL` while `STARTED`; non-null `>= 0` once finalized |
| `startedAt` | `Instant` | `started_at` | `TIMESTAMPTZ` | `NOT NULL` | — | Populated using `clock_timestamp()` when persisted before HTTP call |
| `completedAt` | `Instant` | `completed_at` | `TIMESTAMPTZ` | `NULL` | — | `NULL` while `STARTED`; non-null once finalized |

- Unique constraint: `uq_delivery_attempts_event_cycle_attempt` on `(outbox_event_id, delivery_cycle, attempt_number)`.
- Lifecycle shape `CHECK` constraint (`chk_attempt_lifecycle_fields`):
  ```sql
  CHECK (
      (outcome = 'STARTED' AND completed_at IS NULL AND duration_ms IS NULL)
      OR
      (outcome <> 'STARTED' AND completed_at IS NOT NULL AND duration_ms IS NOT NULL AND duration_ms >= 0 AND completed_at >= started_at)
  )
  ```
- **Scope of `CHECK` vs. transition protection:** `chk_attempt_lifecycle_fields` validates only the **current row state shape** (ensuring `STARTED` rows have null completion metadata and non-`STARTED` rows have valid completion metadata). One-way transition protection (`STARTED -> SUCCESS | RETRYABLE_FAILURE | PERMANENT_FAILURE | ABANDONED`) is enforced by the conditional `UPDATE ... WHERE outcome = 'STARTED' AND claim_token = :claimToken` under the parent `outbox_events` row lock — **not** by the `CHECK` constraint alone.

---

### 3.7 `order_db` — `dead_letter_events` (`DeadLetterEvent`)

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `id` | `UUID` | `id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`@GeneratedValue(strategy = GenerationType.UUID)`) |
| `outboxEventId` | `UUID` | `outbox_event_id` | `UUID` | `NOT NULL` | — | `FK -> outbox_events(id) ON DELETE RESTRICT` |
| `deliveryCycle` | `Integer` | `delivery_cycle` | `INTEGER` | `NOT NULL` | — | `CHECK (delivery_cycle >= 1)` |
| `failureReason` | `String` | `failure_reason` | `TEXT` | `NOT NULL` | — | Summary of permanent or retry-exhausted failure |
| `totalAttempts` | `Integer` | `total_attempts` | `INTEGER` | `NOT NULL` | — | `CHECK (total_attempts >= 1)` (actual attempts executed in this cycle) |
| `status` | `DeadLetterStatus` | `status` | `VARCHAR(32)` | `NOT NULL` | — | `CHECK (status IN ('OPEN', 'REPLAYED'))` |
| `deadLetteredAt` | `Instant` | `dead_lettered_at` | `TIMESTAMPTZ` | `NOT NULL` | `clock_timestamp()` | Wall-clock time event entered DLQ for this cycle |
| `replayedAt` | `Instant` | `replayed_at` | `TIMESTAMPTZ` | `NULL` | — | Populated via `clock_timestamp()` when replayed (`OPEN -> REPLAYED`) |

- Unique constraint: `uq_dead_letter_event_cycle` on `(outbox_event_id, delivery_cycle)`.
- Cross-column check `chk_dead_letter_replayed_at`: `(status = 'OPEN' AND replayed_at IS NULL) OR (status = 'REPLAYED' AND replayed_at IS NOT NULL)`.

---

### 3.8 `receiver_db` — `received_events` (`ReceivedEvent`)

Evolved from existing `processed_events` (`ProcessedEvent`):

| Java Field | Java Type | Column Name | SQL Type | Nullable | Default | Constraints / Notes |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `eventId` | `UUID` | `event_id` | `UUID` | `NOT NULL` | — | `PRIMARY KEY` (`received_events_pkey`) |
| `eventType` | `String` | `event_type` | `VARCHAR(128)` | `NOT NULL` | — | Incoming webhook event type |
| `sourceService` | `String` | `source_service` | `VARCHAR(64)` | `NOT NULL` | — | Originating service identifier (`order-service`) |
| `aggregateId` | `UUID` | `aggregate_id` | `UUID` | `NOT NULL` | — | Originating aggregate UUID (`orders.id`) |
| `payload` | `tools.jackson.databind.JsonNode` | `payload` | `JSONB` | `NOT NULL` | — | `@JdbcTypeCode(SqlTypes.JSON)` |
| `payloadHash` | `String` | `payload_hash` | `VARCHAR(64)` | `NOT NULL` | — | SHA-256 hex digest of RFC 8785 canonical JSON payload |
| `occurredAt` | `Instant` | `occurred_at` | `TIMESTAMPTZ` | `NOT NULL` | — | Immutable business event occurrence time from payload (`occurredAt`) |
| `receivedAt` | `Instant` | `received_at` | `TIMESTAMPTZ` | `NOT NULL` | — | Explicitly assigned when HTTP request arrives at receiver |
| `processedAt` | `Instant` | `processed_at` | `TIMESTAMPTZ` | `NULL` (during TX) | **None** | Assigned explicitly via `clock_timestamp()` / post-effect timestamp after local DB side effect succeeds and before commit |

#### `ReceivedEvent` Local Business Effect, `received_at`, `processed_at` & Deferred Commit-Time Trigger
- **Defined receiver local business effect (Option A — Idempotent Event Ingestion Sink):** For this project scope, durable persistence of the authenticated webhook event into `received_events` (along with signature verification, strict JSON validation, RFC 8785 JCS canonicalization, and `payload_hash` integrity checks) **is** the receiver's complete local business effect. No separate receiver domain table is added, preserving the agreed single-table `receiver_db` boundary while demonstrating genuine transactional receiver-side idempotency.
- **Meaning of `received_at` vs. `processed_at`:**
  - `received_at` is captured when the HTTP request first reaches `webhook-receiver` and persisted on the initial deduplication `INSERT`.
  - `processed_at` represents the exact completion timestamp after all receiver processing steps (canonicalization, `payload_hash` verification, and any in-transaction sink/validation work) succeed and the row is ready to commit — it has **no SQL `DEFAULT`** and must never silently mirror receipt time.
- Inside a single `@Transactional` boundary:
  1. Insert into `received_events` with `received_at = requestArrivalTime` and `processed_at = NULL` (`INSERT INTO received_events (..., received_at, processed_at) VALUES (..., :receivedAt, NULL) ON CONFLICT (event_id) DO NOTHING`), deriving `event_id`, `event_type`, `source_service`, `aggregate_id`, and `occurred_at` directly from the HMAC-authenticated JSON body.
     - If `0` rows inserted: fetch existing row by `event_id`; compare `existing.payload_hash` against incoming canonical `payloadHash` -> matching returns `200 OK` (idempotent duplicate); mismatch throws conflict (`409 Conflict`) and rolls back.
  2. If `1` row inserted: complete all in-transaction receiver processing/validation steps.
  3. Only **after** those local processing steps succeed, explicitly update `processed_at = clock_timestamp()` before committing.
  4. If processing fails, the entire transaction rolls back, leaving zero orphaned `received_events` rows.
- **Database-level commit safeguard inspecting the current stored row:**
  Because a deferred `AFTER INSERT` trigger fires at `COMMIT` holding the historical `NEW` tuple (where `processed_at` was `NULL`) even after a later `UPDATE` populated the row, the trigger function **must query the current stored row** from `received_events` using `NEW.event_id`:
  ```sql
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
  ```
  - If the row still exists at `COMMIT` (`FOUND`) and `v_processed_at IS NULL`, PostgreSQL raises an exception and rolls back the entire transaction.
  - If an `UPDATE` later in the same transaction populated `processed_at`, `v_processed_at` is non-null and commit succeeds.
  - If the row no longer exists (`NOT FOUND`, e.g., deleted in the same transaction), `IF FOUND` handles the missing row safely without falsely failing on a stale `NEW` tuple.

---

## 4. PostgreSQL Time Semantics, Dispatcher, Lease, Finalization & Replay Protocols

### 4.1 PostgreSQL `clock_timestamp()` vs. `NOW()`
PostgreSQL `NOW()` (synonym for `transaction_timestamp()`) freezes at the start of the current database transaction and does **not** advance during transaction execution or lock waits. Therefore:
- **`clock_timestamp()` is mandatory** for all operational time checks and operational timestamps:
  - Outbox eligibility checks (`next_attempt_at <= clock_timestamp()`)
  - Lease assignment (`locked_until = clock_timestamp() + :leaseDuration`)
  - Lease-expiration detection (`locked_until <= clock_timestamp()`)
  - Worker ownership validation **after** acquiring the `outbox_events` row lock (`locked_until > clock_timestamp()`)
  - Recovery completion timestamps (`completed_at = clock_timestamp()`) and duration calculations (`clock_timestamp() - started_at`)
  - Delivery attempt start timestamps (`started_at = clock_timestamp()`) and normal completion timestamps (`completed_at = clock_timestamp()`, `processed_at = clock_timestamp()`)
  - Retry scheduling (`next_attempt_at = clock_timestamp() + :backoffWithJitter`)
  - DLQ entry (`dead_lettered_at = clock_timestamp()`) and replay eligibility/timestamps (`replayed_at = clock_timestamp()`, `next_attempt_at = clock_timestamp()`)
  - Receiver `processed_at = clock_timestamp()` after local side effects complete
- **`NOW()` is retained** only for ordinary transaction-consistent entity creation/mutation timestamps (`created_at`, `updated_at` on `users`, `products`, `orders`, and initial `outbox_events` insertion during order placement).

### 4.2 Capacity-Aware Worker-Pull Claiming (Zero Queue-Wait Lease Expiry)
To prevent events from being claimed into `IN_PROGRESS` and expiring in a `ThreadPoolTaskExecutor` queue before HTTP execution begins:
1. The scheduled dispatcher inspects available `ThreadPoolTaskExecutor` execution slots (`availableSlots = maxConcurrency - activeCount`, with zero-backlog/bounded submission so tasks are not queued ahead of claim).
2. For each available worker slot, the dispatcher submits a lightweight worker runnable (no event is claimed yet).
3. **Only when the worker runnable actually starts executing on a thread** does it open a short claim transaction:
   - Lock and select **one** eligible event using PostgreSQL `LIMIT 1` followed by `FOR UPDATE SKIP LOCKED`:
     ```sql
     SELECT id
     FROM outbox_events
     WHERE status = 'PENDING'
       AND next_attempt_at <= clock_timestamp()
     ORDER BY next_attempt_at ASC, created_at ASC
     LIMIT 1
     FOR UPDATE SKIP LOCKED;
     ```
   - If none is due, commit/exit immediately.
   - Otherwise update that `OutboxEvent` to `status = 'IN_PROGRESS'`, fresh `claim_token = UUID.randomUUID()`, `locked_by = workerId`, `locked_until = clock_timestamp() + :leaseDuration`, `updated_at = clock_timestamp()`.
   - Insert `EventDeliveryAttempt` with `outcome = 'STARTED'`, `attempt_number = retry_count + 1`, `started_at = clock_timestamp()`, `completed_at = NULL`, `duration_ms = NULL`, and **commit the claim transaction**.
4. Immediately after the claim transaction commits, the worker executes the bounded HTTP delivery request (`RestClient` connect + read timeouts strictly bounded below `leaseDuration` with a safety margin, e.g., `7s` max HTTP timeout vs. `30s` lease).

### 4.3 Lock-Ordered Stale-Worker Protection (`OutboxEvent` First, `EventDeliveryAttempt` Second)
Both **normal worker finalization** and **lease-expiration recovery** acquire locks in the same parent-first order (`outbox_events` row lock **first**, `event_delivery_attempts` update **second**) inside one database transaction:

#### Protocol A — Normal Worker Completion
1. Begin database transaction.
2. Lock `OutboxEvent` first:
   ```sql
   SELECT *
   FROM outbox_events
   WHERE id = :outboxEventId
   FOR UPDATE;
   ```
3. **After** acquiring the `outbox_events` row lock, evaluate ownership against the **actual database wall clock (`clock_timestamp()`)** — never `NOW()`, so a transaction that waited on a lock cannot authorize an expired lease using transaction-start time:
   - Row exists,
   - `status = 'IN_PROGRESS'`,
   - `claim_token = :claimToken`, and
   - `locked_until > clock_timestamp()`.
   If any condition fails, the worker no longer owns the claim; roll back immediately **without** modifying `EventDeliveryAttempt` or `OutboxEvent`.
4. Update `EventDeliveryAttempt` second (only while `outcome = 'STARTED'` and `claim_token = :claimToken`):
   ```sql
   UPDATE event_delivery_attempts
   SET outcome       = :finalOutcome,
       http_status   = :httpStatus,
       error_message = :errorMessage,
       completed_at  = clock_timestamp(),
       duration_ms   = GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (clock_timestamp() - started_at)) * 1000))::BIGINT
   WHERE id = :attemptId
     AND outbox_event_id = :outboxEventId
     AND claim_token = :claimToken
     AND outcome = 'STARTED';
   ```
   Assert `affectedRows == 1`; otherwise throw and roll back.
5. Update `OutboxEvent` according to `:finalOutcome` and clear `locked_by = NULL`, `claim_token = NULL`, `locked_until = NULL`, `updated_at = clock_timestamp()`:
   - **`SUCCESS`:** Set `status = 'PROCESSED'`, `processed_at = clock_timestamp()`, `last_error = NULL`.
   - **`RETRYABLE_FAILURE`:**
     - If `retry_count < max_retries`: increment `retry_count = retry_count + 1`, set `status = 'PENDING'`, `next_attempt_at = clock_timestamp() + :backoffWithJitter`, `processed_at = NULL`, `last_error = :errorSummary`.
     - Otherwise (`retry_count >= max_retries`): transition to `status = 'DEAD_LETTERED'` (without exceeding `max_retries`), `processed_at = NULL`, `last_error = :errorSummary`, and insert `DeadLetterEvent` (`delivery_cycle = outbox.delivery_cycle`, `total_attempts = retry_count + 1`, `status = 'OPEN'`, `dead_lettered_at = clock_timestamp()`).
   - **`PERMANENT_FAILURE`:** Transition directly to `status = 'DEAD_LETTERED'`, `processed_at = NULL`, `last_error = :errorSummary`, and insert `DeadLetterEvent` (`delivery_cycle = outbox.delivery_cycle`, `total_attempts = retry_count + 1`, `status = 'OPEN'`, `dead_lettered_at = clock_timestamp()`).
6. Commit.

#### Protocol B — Lease-Expiration Recovery
1. Begin database transaction.
2. Lock one expired `OutboxEvent` first using `LIMIT 1` followed by `FOR UPDATE SKIP LOCKED`:
   ```sql
   SELECT *
   FROM outbox_events
   WHERE status = 'IN_PROGRESS'
     AND locked_until <= clock_timestamp()
   ORDER BY locked_until ASC
   LIMIT 1
   FOR UPDATE SKIP LOCKED;
   ```
3. Update its unfinished `EventDeliveryAttempt` second:
   ```sql
   UPDATE event_delivery_attempts
   SET outcome       = 'ABANDONED',
       error_message = :abandonReason,
       completed_at  = clock_timestamp(),
       duration_ms   = GREATEST(0, FLOOR(EXTRACT(EPOCH FROM (clock_timestamp() - started_at)) * 1000))::BIGINT
   WHERE outbox_event_id = :outboxEventId
     AND delivery_cycle = :deliveryCycle
     AND claim_token = :claimToken
     AND outcome = 'STARTED';
   ```
   Assert `affectedRows == 1`.
4. Apply conservative retry-budget transition on `OutboxEvent` (clearing `locked_by = NULL`, `claim_token = NULL`, `locked_until = NULL`, `updated_at = clock_timestamp()`):
   - If `retry_count < max_retries`: increment `retry_count = retry_count + 1`, set `status = 'PENDING'`, `next_attempt_at = clock_timestamp() + :backoffWithJitter`, `processed_at = NULL`.
   - If `retry_count >= max_retries`: set `status = 'DEAD_LETTERED'`, `processed_at = NULL`, and insert `DeadLetterEvent` (`delivery_cycle = outbox.delivery_cycle`, `total_attempts = retry_count + 1`, `status = 'OPEN'`, `dead_lettered_at = clock_timestamp()`).
5. Commit.

#### Serialization Between Concurrent Completion & Recovery
Consistent parent-first locking (`outbox_events` first, `event_delivery_attempts` second) serializes concurrent normal completion (Protocol A) and lease recovery (Protocol B) on the `outbox_events(id)` row lock and prevents lock-order inversion between those two operations:
- If Protocol A acquires the `outbox_events` lock first while `locked_until > clock_timestamp()`, it finalizes the `STARTED` attempt and transitions `OutboxEvent` out of `IN_PROGRESS` (clearing `claim_token` and `locked_until`), so Protocol B skips/ignores the row.
- If Protocol B acquires the lock first after lease expiry, it marks the `STARTED` attempt `ABANDONED` and clears `claim_token` / changes `OutboxEvent.status`; when a slow worker running Protocol A subsequently acquires the `outbox_events` lock, Step 3 (`status = 'IN_PROGRESS' AND claim_token = :claimToken AND locked_until > clock_timestamp()`) fails cleanly and Protocol A rolls back without touching the `ABANDONED` attempt or `OutboxEvent`.

### 4.4 Retry Semantics
- **Initial attempt:** `retry_count = 0`, `attempt_number = 1`.
- **Invariant within a `delivery_cycle`:** `attempt_number = retry_count + 1`, and `retry_count <= max_retries`.
- **`maxRetries`:** Additional retries permitted after the initial attempt (`maxRetries = 5` permits up to `6` total attempts per cycle if all failures are retryable or abandoned).
- **Normal worker retryable failure:** If `retry_count < max_retries`, increment `retry_count` and schedule another `PENDING` attempt with jittered backoff; otherwise transition to `DEAD_LETTERED` without exceeding `max_retries`.
- **Permanent failure:** Transitions directly to `DEAD_LETTERED` even when `retry_count < max_retries`.
- **Abandoned attempt:** Consumes 1 attempt from the current cycle's retry budget conservatively (identical budget transition to `RETRYABLE_FAILURE`).
- **`DeadLetterEvent.totalAttempts`:** Always equals the actual number of attempts executed in that delivery cycle (`retry_count + 1`).

### 4.5 Atomic & Concurrency-Safe DLQ Replay Protocol (`OutboxEvent` First, `DeadLetterEvent` Second)
To maintain a consistent parent-first lock order (`outbox_events` first, child `dead_letter_events` second) across all outbox-related operations:
1. Perform an initial non-locking lookup (`SELECT outbox_event_id FROM dead_letter_events WHERE id = :dlqId`) to obtain `:outboxEventId` (missing -> `404 Not Found`).
2. Begin database transaction.
3. Lock the parent `OutboxEvent` **first**:
   ```sql
   SELECT *
   FROM outbox_events
   WHERE id = :outboxEventId
   FOR UPDATE;
   ```
4. Lock the child `DeadLetterEvent` **second**:
   ```sql
   SELECT *
   FROM dead_letter_events
   WHERE id = :dlqId
   FOR UPDATE;
   ```
   (Verify `DeadLetterEvent.outboxEventId.equals(OutboxEvent.id)`.)
5. Verify `DeadLetterEvent.status == DeadLetterStatus.OPEN` (if already `REPLAYED` -> abort with `409 Conflict`).
6. Verify `OutboxEvent.status == OutboxStatus.DEAD_LETTERED` (mismatch -> `409 Conflict`).
7. Verify `OutboxEvent.deliveryCycle.equals(DeadLetterEvent.deliveryCycle)` (mismatch -> `409 Conflict`).
8. Conditionally update `DeadLetterEvent`:
   ```sql
   UPDATE dead_letter_events
   SET status      = 'REPLAYED',
       replayed_at = clock_timestamp()
   WHERE id = :dlqId
     AND status = 'OPEN';
   ```
   Assert `affectedRows == 1`.
9. Update `OutboxEvent`:
   - Increment `delivery_cycle = delivery_cycle + 1`
   - Reset `retry_count = 0`
   - Set `status = 'PENDING'`
   - Set `next_attempt_at = clock_timestamp()`
   - Clear `locked_by = NULL`, `claim_token = NULL`, `locked_until = NULL`, `processed_at = NULL`, `last_error = NULL`
   - Set `updated_at = clock_timestamp()`
10. Commit.

- **Concurrency guarantee:** Simultaneous replay requests obtain the same `outbox_event_id` and serialize on `outbox_events(id)` `FOR UPDATE` first (then `dead_letter_events(id)` `FOR UPDATE`). The second request observes `DeadLetterEvent.status = 'REPLAYED'` (and `OutboxEvent.status = 'PENDING'`) and fails cleanly with `409 Conflict`, never double-incrementing `delivery_cycle`. All prior `dead_letter_events` and `event_delivery_attempts` rows remain preserved (`ON DELETE RESTRICT`). If the new cycle fails permanently or exhausts retries, a new `DeadLetterEvent` is inserted for `(outbox_event_id, new_delivery_cycle)`.

---

## 5. Webhook Timestamps, HMAC Signing, and RFC 8785 JCS Payload Hashing

### 5.1 Timestamp Separation & Authenticated Event Identity
- **Authenticated JSON envelope fields:** Every outgoing webhook request includes `eventId` (from `OutboxEvent.id`), `eventType`, `sourceService`, `aggregateId`, and `occurredAt` as required fields **inside the signed JSON request body** alongside the order payload.
- **No unsigned identity trust:** `webhook-receiver` derives `received_events.event_id`, `event_type`, `source_service`, `aggregate_id`, and `occurred_at` strictly from the HMAC-authenticated JSON body — it must **never** independently trust an unsigned `X-Event-Id` header. (If an optional convenience header is ever sent for tracing, either include it in the signed input or verify it strictly matches the authenticated body and reject mismatches.)
- **Why unsigned headers break deduplication:** If `eventId` were accepted from an unsigned header, an attacker or faulty intermediary replaying a legitimately signed request body could mutate `X-Event-Id` to a new UUID while keeping the valid HMAC intact, bypassing `received_events` primary-key deduplication (`event_id`) or polluting `event_id` records ahead of legitimate deliveries.
- **`occurredAt` (business occurrence time):** Immutable timestamp when the order event occurred in `order-service`; included inside the signed JSON payload (`occurredAt`) and persisted in `received_events.occurred_at`. Never modified by retries or replays.
- **`X-Webhook-Timestamp` (HTTP signing timestamp):** Ephemeral delivery-attempt timestamp generated **freshly on every HTTP delivery attempt** (including retries/replays), covered by the HMAC signature (`X-Webhook-Timestamp + "." + exact raw HTTP request body bytes`), validated by `webhook-receiver` for replay-window freshness independently of `occurredAt`, and **never** persisted as `received_events.occurred_at`.

### 5.2 Strict JSON Parsing & RFC 8785 JCS Canonicalization (`payloadHash`)
PostgreSQL `JSONB` normalizes whitespace and key ordering; therefore `payload_hash` must never hash raw `JSONB` serialization or arbitrary serializer formatting. Both `order-service` and `webhook-receiver` enforce the identical parsing and **RFC 8785 JCS** canonicalization contract:

1. **Mandatory strict duplicate-key input validation (before canonicalization):**
   - Enable strict duplicate-property detection during JSON parsing in **both** sender and receiver parsing paths (e.g., Jackson `StreamReadFeature.STRICT_DUPLICATE_DETECTION`).
   - Reject any JSON object containing duplicate property names (`400 Bad Request` / failure) rather than silently applying last-value-wins or first-value-wins semantics.
2. **Object-key sorting:** Recursively sort all JSON object property names in lexicographical UTF-16 code-unit order (matching RFC 8785 §3.2.3 / Java `String::compareTo`).
3. **Array order preservation:** Preserve exact array element sequence; canonicalize each element recursively.
4. **String escaping & Unicode handling:** Emit raw UTF-8 characters without unnecessary `\uXXXX` escapes; escape only mandatory JSON control characters (`\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`, and lowercase `\u00xx` for `U+0000..U+001F`).
5. **Number serialization & INR Monetary Representation:**
   - Standard JSON numbers follow RFC 8785 / ECMAScript `Number.prototype.toString` normalization (e.g., `1.0` -> `1`, no trailing `.0`, no leading `+`, lowercase `e`).
   - **Monetary values in event payloads (`totalAmount`, `unitPrice`, `lineTotal`):** Always denominated in `INR` and represented as **canonical fixed-scale decimal strings** (e.g., `"1499.00"`, `BigDecimal.setScale(2, RoundingMode.UNNECESSARY).toPlainString()`) rather than JSON numeric literals to eliminate IEEE-754 rounding and `1` vs `1.0` vs `1.00` ambiguity.
   - Numeric JSON fields (such as `schemaVersion` or integer `quantity`) must remain within IEEE-754 safe integer bounds (`|n| <= 2^53 - 1`), ensuring `1` and `1.0` normalize identically to `1` under JCS.
6. **Booleans & null:** Lowercase `true`, `false`, `null`.
7. **UTF-8 compact output:** Zero insignificant whitespace (`:`, `,` unpadded), encoded as UTF-8 bytes.
8. **Hash:** Lowercase 64-char SHA-256 hex digest over the canonical UTF-8 byte sequence (`payload_hash`).

#### Signing vs. Payload Consistency Distinction
- **HMAC-SHA256 (`X-Webhook-Signature`):** Computed/verified over `X-Webhook-Timestamp` + `.` + exact **raw HTTP request body bytes** (`byte[]`).
- **`payloadHash`:** Computed over RFC 8785 JCS canonicalized JSON (after duplicate-key validation) to enforce logical payload consistency on duplicate `event_id` deliveries.

#### Mandatory Canonicalization & Integrity Verification Tests
Future testing phases must include automated tests with shared sender/receiver golden test vectors covering:
1. Different JSON object key ordering -> identical `payloadHash`.
2. Different insignificant whitespace/indentation -> identical `payloadHash`.
3. Equivalent numeric representations per JCS (`1` vs `1.0` on non-monetary numbers) and canonical fixed-scale decimal strings for `INR` monetary fields -> identical `payloadHash`.
4. Rejection of JSON objects containing duplicate property names (no silent last-value-wins or first-value-wins).
5. Different logical values -> different `payloadHash`.
6. Duplicate `event_id` delivered with a mismatched `payloadHash` -> `409 Conflict` without mutating existing `received_events`.

---

## 6. Jackson 3 JSONB Configuration (Spring Boot `4.2.0` / Hibernate `7.4.x`)

- Both `OutboxEvent.payload` and `ReceivedEvent.payload` use:
  - Field type: `tools.jackson.databind.JsonNode`
  - Annotations: `@JdbcTypeCode(SqlTypes.JSON)` and `@Column(name = "payload", columnDefinition = "jsonb", nullable = false)`
- Both `order-service/src/main/resources/application.yml` and `webhook-receiver/src/main/resources/application.yml` must configure Hibernate's Jackson 3 mapper explicitly:
  ```yaml
  spring:
    jpa:
      properties:
        hibernate.type.json_format_mapper: org.hibernate.type.format.jackson.Jackson3JsonFormatMapper
  ```
- **Verification requirement:** Do not assume Spring Boot's Jackson 3 defaults automatically wire Hibernate to Jackson 3. During Phase 2.3, verify against the resolved Hibernate `7.4.x` + Jackson 3 classpath artifacts in **both** services that `Jackson3JsonFormatMapper` initializes cleanly, passes `ddl-auto=validate`, and round-trips `tools.jackson.databind.JsonNode` to/from PostgreSQL `JSONB`.

---

## 7. Entity Relationships, Enums, Indexes, UUIDs & Timestamps

### 7.1 Relationships & `ON DELETE` Policies
- `User` 1 -> N `Order` (`orders.user_id -> users.id`, `ON DELETE RESTRICT`)
- `Order` 1 -> N `OrderItem` (`order_items.order_id -> orders.id`, `ON DELETE RESTRICT`)
- `Product` 1 -> N `OrderItem` (`order_items.product_id -> products.id`, `ON DELETE RESTRICT`; soft-deactivated via `active = false`)
- `Order` 1 -> N `OutboxEvent` (logical aggregate `aggregate_type = 'ORDER'`, `aggregate_id = orders.id`; no SQL FK)
- `OutboxEvent` 1 -> N `EventDeliveryAttempt` (`event_delivery_attempts.outbox_event_id -> outbox_events.id`, `ON DELETE RESTRICT`)
- `OutboxEvent` 1 -> N `DeadLetterEvent` (`dead_letter_events.outbox_event_id -> outbox_events.id`, `ON DELETE RESTRICT`)

### 7.2 Enum Persistence (`@Enumerated(EnumType.STRING)` -> `VARCHAR(32)` + SQL `CHECK`)
- `Role`: `USER`, `ADMIN`
- `OrderStatus`: `PLACED`
- `OutboxStatus`: `PENDING`, `IN_PROGRESS`, `PROCESSED`, `DEAD_LETTERED`
- `DeliveryOutcome`: `STARTED`, `SUCCESS`, `RETRYABLE_FAILURE`, `PERMANENT_FAILURE`, `ABANDONED`
- `DeadLetterStatus`: `OPEN`, `REPLAYED`

### 7.3 Indexes (Purpose-Driven)
- **`order_db`:**
  - `uq_users_email_lower` (`UNIQUE (LOWER(email))`)
  - `idx_products_active_created_at` (`(created_at DESC) WHERE active = TRUE`)
  - `idx_orders_user_created_at` (`(user_id, created_at DESC)`) — covers user history & `user_id` FK
  - `idx_order_items_product_id` (`(product_id)`) — covers `product_id` FK (`order_id` covered by `uq_order_items_order_product`)
  - `idx_outbox_pending_poll` (`(next_attempt_at, created_at) WHERE status = 'PENDING'`)
  - `idx_outbox_in_progress_lease` (`(locked_until) WHERE status = 'IN_PROGRESS'`)
  - `idx_outbox_aggregate` (`(aggregate_type, aggregate_id)`)
  - `idx_dead_letter_status_time` (`(status, dead_lettered_at DESC)`)
- **`receiver_db`:**
  - `idx_received_events_aggregate` (`(aggregate_id)`)
  - `idx_received_events_type_received_at` (`(event_type, received_at DESC)`)

### 7.4 UUID & Timestamp Strategy
- **`order_db` PKs:** `@GeneratedValue(strategy = GenerationType.UUID)` (Hibernate random UUIDv4). Leave `id == null` before `persist()` so no `Persistable` boilerplate is required.
- **`receiver_db` PK (`ReceivedEvent.eventId`):** Producer-supplied UUID inserted via `INSERT ... ON CONFLICT (event_id) DO NOTHING`.
- **Timestamps:** PostgreSQL `TIMESTAMPTZ` <-> Java `java.time.Instant` (UTC); `@PrePersist`/`@PreUpdate` for entity `createdAt`/`updatedAt`, `clock_timestamp()` for operational outbox/attempt/DLQ/replay/receiver completion times.
- **No Lombok `@Data`:** Explicit constructors, getters, and JPA-safe `equals`/`hashCode`.

---

## 8. ER Diagrams

### 8.1 `order_db` (`order-service`)

```mermaid
erDiagram
    users {
        uuid id PK
        varchar full_name
        varchar email UK
        varchar password_hash
        varchar role
        boolean enabled
        timestamptz created_at
        timestamptz updated_at
    }

    products {
        uuid id PK
        varchar sku UK
        varchar name
        text description
        numeric price
        integer stock_quantity
        boolean active
        timestamptz created_at
        timestamptz updated_at
    }

    orders {
        uuid id PK
        uuid user_id FK
        varchar status
        numeric total_amount
        varchar currency
        varchar idempotency_key
        varchar request_hash
        timestamptz created_at
        timestamptz updated_at
    }

    order_items {
        uuid id PK
        uuid order_id FK
        uuid product_id FK
        varchar product_name_snapshot
        varchar sku_snapshot
        numeric unit_price
        integer quantity
        numeric line_total
    }

    outbox_events {
        uuid id PK
        varchar aggregate_type
        uuid aggregate_id
        varchar event_type
        jsonb payload
        integer schema_version
        varchar status
        integer retry_count
        integer max_retries
        timestamptz next_attempt_at
        integer delivery_cycle
        varchar locked_by
        uuid claim_token
        timestamptz locked_until
        text last_error
        varchar correlation_id
        timestamptz processed_at
        timestamptz created_at
        timestamptz updated_at
    }

    event_delivery_attempts {
        uuid id PK
        uuid outbox_event_id FK
        integer delivery_cycle
        integer attempt_number
        varchar worker_id
        uuid claim_token
        integer http_status
        varchar outcome
        text error_message
        bigint duration_ms
        timestamptz started_at
        timestamptz completed_at
    }

    dead_letter_events {
        uuid id PK
        uuid outbox_event_id FK
        integer delivery_cycle
        text failure_reason
        integer total_attempts
        varchar status
        timestamptz dead_lettered_at
        timestamptz replayed_at
    }

    users ||--o{ orders : "places"
    orders ||--|{ order_items : "contains"
    products ||--o{ order_items : "referenced_by"
    orders ||..o{ outbox_events : "emits_logical_aggregate"
    outbox_events ||--o{ event_delivery_attempts : "records"
    outbox_events ||--o{ dead_letter_events : "dead_letters_per_cycle"
```

### 8.2 `receiver_db` (`webhook-receiver`)

```mermaid
erDiagram
    received_events {
        uuid event_id PK
        varchar event_type
        varchar source_service
        uuid aggregate_id
        jsonb payload
        varchar payload_hash
        timestamptz occurred_at
        timestamptz received_at
        timestamptz processed_at
    }
```

---

## 9. Flyway V2 Migration Plan & V1 Compatibility

`V1__init_order_outbox_schema.sql` and `V1__init_webhook_schema.sql` remain strictly immutable.

### 9.1 Existing V1 Constraint and Default Inventory (Verified Against `V1__init_order_outbox_schema.sql` and `pg_constraint`)
- **`inventory`:** `inventory_pkey`, `chk_inventory_available_qty_non_negative`, `chk_inventory_reserved_qty_non_negative`.
- **`orders`:** `orders_pkey`, `orders_sku_fkey` (`FOREIGN KEY (sku) REFERENCES inventory(sku)`), `orders_quantity_check` (`CHECK (quantity > 0)`). **`orders.status` is `VARCHAR(32) NOT NULL` with NO database `DEFAULT` and NO `CHECK` constraint in V1.**
- **`outbox_events`:** `outbox_events_pkey`. **`outbox_events.status` is `VARCHAR(32) NOT NULL` with NO database `DEFAULT` and NO `CHECK` constraint in V1.**
- **`processed_events` (`receiver_db`):** `processed_events_pkey`.

Because neither `orders.status` nor `outbox_events.status` has a V1 `CHECK` constraint or status `DEFAULT`, no legacy status defaults or status constraints need to be dropped in `V2` before adding `chk_orders_status` and `chk_outbox_status`. In application code, `order-service` explicitly supplies `OrderStatus.PLACED` when creating an order. Meanwhile, `orders_sku_fkey` and `orders_quantity_check` on `orders` must be dropped cleanly before dropping `sku`, `quantity`, and `inventory`.

### 9.2 `order-service`: `V2__reconcile_order_domain_schema.sql`
1. **Non-empty legacy table safeguard:** `DO $$ ... END $$;` aborts transaction with `RAISE EXCEPTION` if `inventory`, `orders`, or `outbox_events` contains any rows.
2. **Create `users`:**
   - `id UUID PRIMARY KEY NOT NULL` (app-assigned UUID via JPA; no DB default)
   - `full_name VARCHAR(120) NOT NULL` (`CONSTRAINT chk_users_full_name_non_blank CHECK (btrim(full_name) <> '')`)
   - `email VARCHAR(255) NOT NULL`
   - `password_hash VARCHAR(255) NOT NULL`
   - `role VARCHAR(32) NOT NULL` (`CONSTRAINT chk_users_role CHECK (role IN ('USER', 'ADMIN'))`)
   - `enabled BOOLEAN NOT NULL DEFAULT TRUE`
   - `created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`
   - `updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`
   - Unique index `uq_users_email_lower` on `users (LOWER(email))`.
3. **Create `products`:**
   - `id UUID PRIMARY KEY NOT NULL` (app-assigned UUID via JPA; no DB default)
   - `sku VARCHAR(64) NOT NULL` (`CONSTRAINT uq_products_sku UNIQUE (sku)`, `CONSTRAINT chk_products_sku_non_blank CHECK (btrim(sku) <> '')`)
   - `name VARCHAR(200) NOT NULL` (`CONSTRAINT chk_products_name_non_blank CHECK (btrim(name) <> '')`)
   - `description TEXT NULL`
   - `price NUMERIC(19,2) NOT NULL` (`CONSTRAINT chk_products_price_non_negative CHECK (price >= 0)`)
   - `stock_quantity INTEGER NOT NULL` (`CONSTRAINT chk_products_stock_non_negative CHECK (stock_quantity >= 0)`)
   - `active BOOLEAN NOT NULL DEFAULT TRUE`
   - `created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`
   - `updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`
   - Partial index `idx_products_active_created_at` on `products (created_at DESC) WHERE active = TRUE`.
4. **Transform `orders`** (preserving V1 `id UUID PRIMARY KEY`, `status VARCHAR(32) NOT NULL`, `created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`):
   - Drop legacy constraints `orders_sku_fkey` and `orders_quantity_check`.
   - Drop legacy columns `customer_id`, `sku`, `quantity`.
   - Add columns with exact SQL types, nullability, and defaults:
     - `user_id UUID NOT NULL` (`CONSTRAINT fk_orders_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE RESTRICT`)
     - `total_amount NUMERIC(19,2) NOT NULL`
     - `currency VARCHAR(3) NOT NULL DEFAULT 'INR'`
     - `idempotency_key VARCHAR(128) NOT NULL`
     - `request_hash VARCHAR(64) NOT NULL`
     - `updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()`
   - Add named constraints:
     - `CONSTRAINT chk_orders_status CHECK (status IN ('PLACED'))`
     - `CONSTRAINT chk_orders_total_amount CHECK (total_amount >= 0)`
     - `CONSTRAINT chk_orders_currency CHECK (currency = 'INR')`
     - `CONSTRAINT chk_orders_idempotency_key_non_blank CHECK (btrim(idempotency_key) <> '')`
     - `CONSTRAINT uq_orders_user_idempotency_key UNIQUE (user_id, idempotency_key)`
   - Create index `idx_orders_user_created_at` on `orders (user_id, created_at DESC)`.
5. **`DROP TABLE inventory;`** (removes `inventory` and its constraints cleanly after `orders_sku_fkey` is dropped).
6. **Create `order_items`:**
   - `id UUID PRIMARY KEY NOT NULL` (app-assigned UUID via JPA; no DB default)
   - `order_id UUID NOT NULL` (`CONSTRAINT fk_order_items_order FOREIGN KEY (order_id) REFERENCES orders(id) ON DELETE RESTRICT`)
   - `product_id UUID NOT NULL` (`CONSTRAINT fk_order_items_product FOREIGN KEY (product_id) REFERENCES products(id) ON DELETE RESTRICT`)
   - `product_name_snapshot VARCHAR(200) NOT NULL`
   - `sku_snapshot VARCHAR(64) NOT NULL`
   - `unit_price NUMERIC(19,2) NOT NULL` (`CONSTRAINT chk_order_items_unit_price CHECK (unit_price >= 0)`)
   - `quantity INTEGER NOT NULL` (`CONSTRAINT chk_order_items_quantity CHECK (quantity > 0)`)
   - `line_total NUMERIC(19,2) NOT NULL` (`CONSTRAINT chk_order_items_line_total CHECK (line_total >= 0)`)
   - Named constraints: `CONSTRAINT uq_order_items_order_product UNIQUE (order_id, product_id)` and `CONSTRAINT chk_order_items_line_total_exact CHECK (line_total = unit_price * quantity)`.
   - Create index `idx_order_items_product_id` on `order_items (product_id)`.
7. **Evolve `outbox_events`** (preserving V1 `id`, `aggregate_type`, `event_type`, `payload`, `status`, `retry_count`, `max_retries`, `next_attempt_at`, `locked_by`, `locked_until`, `last_error`, `created_at`, `updated_at`):
   - Drop legacy index `idx_outbox_poll`.
   - Alter `aggregate_id` from `VARCHAR(64) NOT NULL` to `UUID NOT NULL` (`USING aggregate_id::uuid`).
   - Add columns with exact SQL types, nullability, and defaults:
     - `schema_version INTEGER NOT NULL DEFAULT 1`
     - `delivery_cycle INTEGER NOT NULL DEFAULT 1`
     - `claim_token UUID NULL`
     - `correlation_id VARCHAR(128) NULL`
     - `processed_at TIMESTAMPTZ NULL`
   - Add named constraints:
     - `CONSTRAINT chk_outbox_status CHECK (status IN ('PENDING', 'IN_PROGRESS', 'PROCESSED', 'DEAD_LETTERED'))`
     - `CONSTRAINT chk_outbox_schema_version CHECK (schema_version > 0)`
     - `CONSTRAINT chk_outbox_retry_budget CHECK (retry_count >= 0 AND max_retries >= 0 AND retry_count <= max_retries)`
     - `CONSTRAINT chk_outbox_delivery_cycle CHECK (delivery_cycle >= 1)`
     - `CONSTRAINT chk_outbox_in_progress_lease` (all lease fields non-null when `IN_PROGRESS`, all `NULL` otherwise)
     - `CONSTRAINT chk_outbox_processed_at` (`processed_at IS NOT NULL` when `PROCESSED`, `NULL` otherwise)
   - Create `idx_outbox_pending_poll`, `idx_outbox_in_progress_lease`, and `idx_outbox_aggregate`.
8. **Create `event_delivery_attempts`:**
   - `id UUID PRIMARY KEY NOT NULL`
   - `outbox_event_id UUID NOT NULL` (`CONSTRAINT fk_delivery_attempts_outbox FOREIGN KEY (outbox_event_id) REFERENCES outbox_events(id) ON DELETE RESTRICT`)
   - `delivery_cycle INTEGER NOT NULL` (`CONSTRAINT chk_attempt_delivery_cycle CHECK (delivery_cycle >= 1)`)
   - `attempt_number INTEGER NOT NULL` (`CONSTRAINT chk_attempt_number CHECK (attempt_number >= 1)`)
   - `worker_id VARCHAR(128) NOT NULL`
   - `claim_token UUID NOT NULL`
   - `http_status INTEGER NULL` (`CONSTRAINT chk_attempt_http_status CHECK (http_status IS NULL OR (http_status BETWEEN 100 AND 599))`)
   - `outcome VARCHAR(32) NOT NULL` (`CONSTRAINT chk_attempt_outcome CHECK (outcome IN ('STARTED', 'SUCCESS', 'RETRYABLE_FAILURE', 'PERMANENT_FAILURE', 'ABANDONED'))`)
   - `error_message TEXT NULL`
   - `duration_ms BIGINT NULL`
   - `started_at TIMESTAMPTZ NOT NULL`
   - `completed_at TIMESTAMPTZ NULL`
   - Named constraints: `CONSTRAINT uq_delivery_attempts_event_cycle_attempt UNIQUE (outbox_event_id, delivery_cycle, attempt_number)` and `chk_attempt_lifecycle_fields`.
9. **Create `dead_letter_events`:**
   - `id UUID PRIMARY KEY NOT NULL`
   - `outbox_event_id UUID NOT NULL` (`CONSTRAINT fk_dead_letter_outbox FOREIGN KEY (outbox_event_id) REFERENCES outbox_events(id) ON DELETE RESTRICT`)
   - `delivery_cycle INTEGER NOT NULL` (`CONSTRAINT chk_dead_letter_delivery_cycle CHECK (delivery_cycle >= 1)`)
   - `failure_reason TEXT NOT NULL`
   - `total_attempts INTEGER NOT NULL` (`CONSTRAINT chk_dead_letter_total_attempts CHECK (total_attempts >= 1)`)
   - `status VARCHAR(32) NOT NULL` (`CONSTRAINT chk_dead_letter_status CHECK (status IN ('OPEN', 'REPLAYED'))`)
   - `dead_lettered_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()`
   - `replayed_at TIMESTAMPTZ NULL`
   - Named constraints: `CONSTRAINT uq_dead_letter_event_cycle UNIQUE (outbox_event_id, delivery_cycle)` and `chk_dead_letter_replayed_at`.
   - Create index `idx_dead_letter_status_time` on `dead_letter_events (status, dead_lettered_at DESC)`.

### 9.3 `webhook-receiver`: `V2__evolve_processed_to_received_events.sql`
1. **Non-empty legacy table safeguard:** `DO $$ ... END $$;` aborts transaction with `RAISE EXCEPTION` if `processed_events` contains any rows.
2. `ALTER TABLE processed_events RENAME TO received_events;`
3. `ALTER INDEX processed_events_pkey RENAME TO received_events_pkey;`
4. Drop default on `received_at` (`ALTER TABLE received_events ALTER COLUMN received_at DROP DEFAULT;` — `received_at TIMESTAMPTZ NOT NULL` supplied explicitly on HTTP request arrival).
5. Add columns with exact SQL types, nullability, and defaults (none):
   - `source_service VARCHAR(64) NOT NULL`
   - `aggregate_id UUID NOT NULL`
   - `payload_hash VARCHAR(64) NOT NULL`
   - `occurred_at TIMESTAMPTZ NOT NULL`
   - `processed_at TIMESTAMPTZ NULL` (explicitly no default; set before commit after local steps succeed)
6. Create `enforce_received_event_processed_at()` trigger function querying current `processed_at` from `received_events WHERE event_id = NEW.event_id`, and attach `CONSTRAINT TRIGGER trg_received_events_require_processed_at_on_commit` (`AFTER INSERT OR UPDATE ON received_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW`).
7. Create `idx_received_events_aggregate` and `idx_received_events_type_received_at`.

---

## 10. Remaining Implementation Verification Requirements (Phase 2.3+)

1. Verify `org.hibernate.type.format.jackson.Jackson3JsonFormatMapper` resolves cleanly on the Spring Boot `4.2.0` / Hibernate `7.4.x` classpath in both `order-service` and `webhook-receiver` and passes `ddl-auto=validate` plus real `tools.jackson.databind.JsonNode` persistence round-trips to PostgreSQL `JSONB`.
2. Verify `trg_received_events_require_processed_at_on_commit` rejects commits where `processed_at` remains `NULL` on the stored row and permits transactions that `INSERT` with `processed_at = NULL` and `UPDATE` `processed_at` after side effects before `COMMIT`.
3. Verify `chk_orders_status`, `chk_orders_currency`, `chk_outbox_status`, `chk_order_items_line_total_exact`, `chk_outbox_retry_budget`, `chk_outbox_in_progress_lease`, `chk_outbox_processed_at`, and `chk_attempt_lifecycle_fields` directly in PostgreSQL during Phase 2.3 and Phase 9 integration tests.
4. Verify strict duplicate-key JSON rejection (`STRICT_DUPLICATE_DETECTION`) and RFC 8785 JCS canonicalization parity across sender and receiver with shared test vectors.
