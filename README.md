# reliable-order-processing-system

Fault-tolerant Java 21 / Spring Boot `4.2.0` multi-module Maven backend demonstrating reliable event delivery using the **Transactional Outbox** pattern and an **idempotent webhook receiver**.

## Architecture Summary

- **`order-service`** (`com.barathjogi.orderservice`, port `8080`) -> PostgreSQL `order_db` (host port `5432`)
- **`webhook-receiver`** (`com.barathjogi.webhookreceiver`, port `8081`) -> PostgreSQL `receiver_db` (host port `5433`)

See detailed specifications and architecture docs:
- [Project Specification](docs/PROJECT_SPEC.md)
- [Development Phases (Phase 0 – Phase 10)](docs/DEVELOPMENT_PHASES.md)
- [System Overview](docs/architecture/SYSTEM_OVERVIEW.md)

## Local Setup (Phase 1)

1. Create a local `.env` file from `.env.example` (do **not** commit `.env`):

```bash
cp .env.example .env
```

2. Start both PostgreSQL 16 containers (`order-db` on `5432` and `receiver-db` on `5433`):

```bash
docker compose up -d
docker compose ps
```

3. Build and verify the multi-module Maven reactor:

```bash
mvn clean verify
```

4. Run each application independently and check Actuator health:

```bash
mvn -pl order-service spring-boot:run
mvn -pl webhook-receiver spring-boot:run
```

- Order Service health: `http://localhost:8080/actuator/health`
- Webhook Receiver health: `http://localhost:8081/actuator/health`

## Current Phase Status

- **Phase 0:** `APPROVED` — Initial repository setup
- **Phase 1:** `IN_PROGRESS` — Reconciled multi-module Spring Boot `4.2.0` scaffolding, isolated PostgreSQL containers, Actuator health endpoints, Log4j2, CI, and project docs (awaiting review)
- **Phases 2–10:** `PLANNED` — Schema reconciliation, JWT auth, atomic order + outbox, `SKIP LOCKED` dispatcher, backoff/DLQ, HMAC idempotent webhooks, replay, Testcontainers/WireMock suites, and hardening
