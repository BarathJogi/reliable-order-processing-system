# Development Phases

Status legend:
- `APPROVED`: Completed and reviewed/accepted.
- `IN_PROGRESS`: Currently under execution or awaiting review.
- `PLANNED`: Scheduled for a future phase; not yet implemented.

---

## Phase 0: Repository Initialization
- **Status:** `APPROVED`
- **Objectives:** Initialize the Git repository, base README, license, and initial `.gitignore`.
- **Implementation Tasks:**
  - Create GitHub/local repository and initial commit (`9866718`).
  - Add base `LICENSE`, `.gitignore`, and starter `README.md`.
- **Expected Deliverables:** Initialized Git repository with clean history.
- **Acceptance Criteria:** Repository exists with valid `.gitignore` and `LICENSE`.

---

## Phase 1: Application Scaffolding & Repository Reconciliation
- **Status:** `IN_PROGRESS`
- **Objectives:** Reconcile the multi-module Maven repository (`order-service`, `webhook-receiver`) on Java 21 and Spring Boot `4.2.0` with two isolated PostgreSQL 16 containers, Actuator health checks, Log4j2 logging, CI, and baseline documentation without introducing business APIs or deleting unreviewed domain artifacts.
- **Implementation Tasks:**
  - Preserve Git safety (`backup/pre-phase1-e1604f9` and reconciliation branch).
  - Keep root Maven aggregator `pom.xml` with `order-service` (`8080`) and `webhook-receiver` (`8081`) producing independent executable JARs.
  - Configure two separate `postgres:16-alpine` containers (`order-db` on `5432`, `receiver-db` on `5433`) with separate volumes, healthchecks, and environment variables (`.env.example`, `.gitignore`).
  - Add `spring-boot-starter-actuator` exposing only `/actuator/health` with `show-details: never` and `management.health.db.enabled: true`.
  - Ensure Log4j2 is configured without Logback conflicts; remove Testcontainers until testing phases.
  - Preserve existing domain entities and `V1__*.sql` migrations unchanged for Phase 2 review.
  - Create `docs/PROJECT_SPEC.md`, `docs/DEVELOPMENT_PHASES.md`, and `docs/architecture/SYSTEM_OVERVIEW.md`.
  - Verify `.github/workflows/ci.yml` runs `mvn -B -ntp verify` on JDK 21.
- **Expected Deliverables:** Working reconciled multi-module Maven build, healthy `order-db` and `receiver-db` containers, healthy `/actuator/health` endpoints on ports `8080` and `8081`, green `mvn clean verify`, and documentation suite.
- **Acceptance Criteria:**
  - `mvn clean verify` passes from the repository root.
  - Both PostgreSQL containers report `(healthy)`.
  - Both services start independently and return HTTP `200` on `/actuator/health`.
  - No domain features beyond existing preserved Phase 1 artifacts are introduced.

---

## Phase 2: Database Schema Reconciliation & Domain Model
- **Status:** `PLANNED`
- **Objectives:** Review the preserved `e1604f9` entities (`Inventory`, `Order`, `OutboxEvent`, `ProcessedEvent`) and `V1__*.sql` migrations, and reconcile schemas using forward Flyway migrations to the target domain model.
- **Implementation Tasks:**
  - Evaluate `Inventory` vs. `Product` (`stock_quantity`), `Order` + `OrderItem`, `User`, `OutboxEvent`, `EventDeliveryAttempt`, `DeadLetterEvent`, and `ProcessedEvent` vs. `ReceivedEvent`.
  - Author forward Flyway migrations (`V2__...`) preserving migration history cleanly.
  - Implement reconciled JPA entities, repositories, and constraints matching Hibernate `ddl-auto=validate`.
- **Expected Deliverables:** Reviewed, normalized Flyway schema and matching JPA entities + Spring Data repositories across both services.
- **Acceptance Criteria:** Forward migrations apply cleanly on existing and fresh databases; Hibernate `validate` passes for all entities.

---

## Phase 3: Authentication, Security & Catalog/User Management
- **Status:** `PLANNED`
- **Objectives:** Secure `order-service` APIs with JWT authentication and provide user registration/login plus product catalog & stock management endpoints.
- **Implementation Tasks:**
  - Add Spring Security and JWT token issuance/validation filters in `order-service`.
  - Implement user registration/authentication endpoints and role checks.
  - Implement product CRUD / stock management APIs with input validation and structured error responses (`ProblemDetail` / uniform API error DTOs).
- **Expected Deliverables:** Secured `order-service` endpoints for auth and product catalog management.
- **Acceptance Criteria:** Unauthenticated requests to protected routes return `401`; valid JWT grants role-appropriate access; stock cannot become negative.

---

## Phase 4: Atomic Order Placement, Stock Reservation & Outbox Persistence
- **Status:** `PLANNED`
- **Objectives:** Implement transactional order creation that atomically validates/decrements `Product.stock_quantity`, persists `Order` and `OrderItem` rows, and writes an `OutboxEvent` in the same ACID transaction.
- **Implementation Tasks:**
  - Implement `POST /api/orders` and `GET /api/orders/{id}` in `order-service`.
  - Use optimistic/pessimistic concurrency control on `Product` stock updates to prevent overselling under concurrent requests.
  - Serialize canonical event payload into `outbox_events` within the `@Transactional` boundary.
- **Expected Deliverables:** Order API, concurrency-safe stock deduction, and atomic outbox insertion.
- **Acceptance Criteria:** Concurrent order placement never drives `stock_quantity < 0`; rolled-back order transactions leave zero outbox rows.

---

## Phase 5: Concurrent Outbox Dispatcher (`FOR UPDATE SKIP LOCKED`)
- **Status:** `PLANNED`
- **Objectives:** Build the background outbox polling and claiming engine supporting safe horizontal scaling across multiple `order-service` instances.
- **Implementation Tasks:**
  - Implement native/JPA query using `FOR UPDATE SKIP LOCKED` to claim batches of due `outbox_events`.
  - Configure lease ownership (`locked_by`, `locked_until`) and scheduled polling intervals.
  - Dispatch HTTP requests to `webhook-receiver` using Spring's `RestClient`.
- **Expected Deliverables:** Concurrent, lease-protected outbox dispatcher service.
- **Acceptance Criteria:** Multiple dispatcher workers process distinct outbox events without duplicate concurrent claims; expired leases are reclaimed cleanly.

---

## Phase 6: Retry Backoff, Jitter, Delivery Attempts & Dead-Letter Queue
- **Status:** `PLANNED`
- **Objectives:** Handle transient vs. permanent delivery failures reliably with auditability and dead-letter isolation.
- **Implementation Tasks:**
  - Record every outbound attempt in `event_delivery_attempts` (`EventDeliveryAttempt`).
  - Implement exponential backoff with jitter for retryable failures.
  - Transition exhausted or non-retryable events to `dead_letter_events` (`DeadLetterEvent`).
- **Expected Deliverables:** Backoff calculator, delivery attempt history logging, and DLQ persistence.
- **Acceptance Criteria:** Transient errors reschedule with increasing jittered delay; exceeding `max_retries` moves events out of active polling into `dead_letter_events`.

---

## Phase 7: HMAC-SHA256 Signed Webhook Delivery & Idempotent Receiver
- **Status:** `PLANNED`
- **Objectives:** Authenticate webhook payloads end-to-end and enforce database-backed idempotency in `webhook-receiver`.
- **Implementation Tasks:**
  - Sign outbound payloads in `order-service` with HMAC-SHA256 (`X-Webhook-Signature`, `X-Webhook-Timestamp`, `X-Event-Id`).
  - Implement `webhook-receiver` endpoint verifying signature in constant time and checking timestamp skew.
  - Persist unique `event_id` in `received_events` inside a transaction to deduplicate replays cleanly.
- **Expected Deliverables:** Signed webhook sender and authenticated, idempotent webhook receiver endpoint.
- **Acceptance Criteria:** Invalid/tampered signatures return `401`/`403`; duplicate `event_id` deliveries are persisted once and return `200 OK`.

---

## Phase 8: DLQ Replay, Crash Recovery & Reconciliation Tooling
- **Status:** `PLANNED`
- **Objectives:** Provide administrative operational endpoints and recovery sweeps for dead-lettered events and stale leases.
- **Implementation Tasks:**
  - Add admin endpoints to list/inspect `DeadLetterEvent` entries and replay single or batch DLQ events back to `outbox_events`.
  - Implement stale-lease recovery sweep for crashed dispatcher workers.
- **Expected Deliverables:** DLQ inspection/replay API and lease-recovery scheduler.
- **Acceptance Criteria:** Replayed DLQ events are re-queued and delivered idempotently; crashed worker leases recover automatically after `locked_until`.

---

## Phase 9: Comprehensive Automated Testing (Unit, Testcontainers & WireMock)
- **Status:** `PLANNED`
- **Objectives:** Introduce Testcontainers and WireMock to build thorough unit, slice, and end-to-end integration test suites.
- **Implementation Tasks:**
  - Add Testcontainers PostgreSQL and WireMock dependencies to test scope.
  - Write unit tests for backoff/jitter, HMAC signing/verification, and order domain validation.
  - Write concurrency tests for stock reservation, `SKIP LOCKED` claiming, WireMock failure/retry simulations, and end-to-end delivery to `webhook-receiver`.
- **Expected Deliverables:** Full automated unit + integration test suite passing in CI.
- **Acceptance Criteria:** All unit and integration tests pass deterministically in `mvn clean verify` and GitHub Actions.

---

## Phase 10: Observability, Load/Failure Testing & Production Hardening
- **Status:** `PLANNED`
- **Objectives:** Harden the system for production operations with metrics, structured logging, load testing, and crash-recovery validation.
- **Implementation Tasks:**
  - Add Micrometer/Actuator metrics for outbox lag, retry counts, DLQ depth, and webhook latency.
  - Run concurrency/load and simulated crash-recovery benchmarks.
  - Finalize operational runbooks and production deployment guidelines.
- **Expected Deliverables:** Production-ready telemetry, load test report, and hardened configuration guide.
- **Acceptance Criteria:** Verified zero lost events and zero duplicate side effects under simulated crashes and high concurrency.
