# reliable-order-processing-system

Fault-tolerant Java 21 / Spring Boot 4 multi-module order processing backend demonstrating reliable event delivery without distributed transactions.

## Problem Statement

When a service persists domain state to a database and publishes an event to a downstream system in separate operations, partial failures create **dual-write inconsistencies** (e.g., an order is committed in PostgreSQL while the downstream notification is lost, or vice versa).

This system solves the dual-write problem using the **Transactional Outbox** pattern:
- Orders, inventory reservations, and outbox events are written atomically inside the same PostgreSQL ACID transaction.
- A background dispatcher claims pending outbox rows safely under concurrency and delivers signed webhooks to the downstream receiver.
- The receiver deduplicates deliveries using an idempotency table keyed by event ID.

## Architecture Flow

```text
+---------------+       ACID TX        +--------------------------+
| order-service | -------------------> | PostgreSQL (orders_db)   |
|  (port 8080)  |                      | - inventory              |
+---------------+                      | - orders                 |
                                       | - outbox_events          |
                                       +--------------------------+
                                                    |
                                                    | poll & claim
                                                    v
+------------------+   HTTP webhook    +--------------------------+
| webhook-receiver | <---------------- | Outbox Dispatcher        |
|   (port 8081)    |                   | (Phase 3)                |
+------------------+                   +--------------------------+
         |
         v
+--------------------------+
| PostgreSQL (webhooks_db) |
| - processed_events       |
+--------------------------+
```

## Local Setup

Start PostgreSQL 16 (creates `orders_db` and `webhooks_db`):

```bash
docker compose up -d
```

Run the test suite (uses Testcontainers PostgreSQL to verify Flyway migrations and Hibernate schema validation):

```bash
mvn -B test
```

## Progress Roadmap

- [x] Phase 1: Multi-module Spring Boot 4 setup, Docker PostgreSQL, Flyway schemas (outbox + idempotency tables), JPA schema validation, Testcontainers smoke tests, GitHub Actions CI
- [ ] Phase 2: Atomic Order + Inventory + Outbox API & JWT security
- [ ] Phase 3: Concurrent `FOR UPDATE SKIP LOCKED` dispatcher, backoff with jitter, and DLQ replay
- [ ] Phase 4: HMAC-SHA256 webhook receiver & crash-recovery load tests
