package com.barathjogi.orderservice.domain;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.EnumType;
import jakarta.persistence.Enumerated;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import org.hibernate.Hibernate;

import java.time.Instant;
import java.util.Objects;
import java.util.UUID;

@Entity
@Table(name = "event_delivery_attempts")
public class EventDeliveryAttempt {

    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    @Column(name = "id", nullable = false, updatable = false)
    private UUID id;

    @Column(name = "outbox_event_id", nullable = false, updatable = false)
    private UUID outboxEventId;

    @Column(name = "delivery_cycle", nullable = false, updatable = false)
    private Integer deliveryCycle;

    @Column(name = "attempt_number", nullable = false, updatable = false)
    private Integer attemptNumber;

    @Column(name = "worker_id", nullable = false, length = 128, updatable = false)
    private String workerId;

    @Column(name = "claim_token", nullable = false, updatable = false)
    private UUID claimToken;

    @Column(name = "http_status")
    private Integer httpStatus;

    @Enumerated(EnumType.STRING)
    @Column(name = "outcome", nullable = false, length = 32)
    private DeliveryOutcome outcome;

    @Column(name = "error_message", columnDefinition = "text")
    private String errorMessage;

    @Column(name = "duration_ms")
    private Long durationMs;

    @Column(name = "started_at", nullable = false, updatable = false)
    private Instant startedAt;

    @Column(name = "completed_at")
    private Instant completedAt;

    protected EventDeliveryAttempt() {
    }

    public EventDeliveryAttempt(
            UUID outboxEventId,
            Integer deliveryCycle,
            Integer attemptNumber,
            String workerId,
            UUID claimToken,
            Instant startedAt
    ) {
        this.outboxEventId = Objects.requireNonNull(outboxEventId, "outboxEventId must not be null");
        this.deliveryCycle = Objects.requireNonNull(deliveryCycle, "deliveryCycle must not be null");
        this.attemptNumber = Objects.requireNonNull(attemptNumber, "attemptNumber must not be null");
        this.workerId = Objects.requireNonNull(workerId, "workerId must not be null");
        this.claimToken = Objects.requireNonNull(claimToken, "claimToken must not be null");
        this.outcome = DeliveryOutcome.STARTED;
        this.startedAt = Objects.requireNonNull(startedAt, "startedAt must not be null");
    }

    public UUID getId() {
        return id;
    }

    public UUID getOutboxEventId() {
        return outboxEventId;
    }

    public Integer getDeliveryCycle() {
        return deliveryCycle;
    }

    public Integer getAttemptNumber() {
        return attemptNumber;
    }

    public String getWorkerId() {
        return workerId;
    }

    public UUID getClaimToken() {
        return claimToken;
    }

    public Integer getHttpStatus() {
        return httpStatus;
    }

    public void setHttpStatus(Integer httpStatus) {
        this.httpStatus = httpStatus;
    }

    public DeliveryOutcome getOutcome() {
        return outcome;
    }

    public void setOutcome(DeliveryOutcome outcome) {
        this.outcome = Objects.requireNonNull(outcome, "outcome must not be null");
    }

    public String getErrorMessage() {
        return errorMessage;
    }

    public void setErrorMessage(String errorMessage) {
        this.errorMessage = errorMessage;
    }

    public Long getDurationMs() {
        return durationMs;
    }

    public void setDurationMs(Long durationMs) {
        this.durationMs = durationMs;
    }

    public Instant getStartedAt() {
        return startedAt;
    }

    public Instant getCompletedAt() {
        return completedAt;
    }

    public void setCompletedAt(Instant completedAt) {
        this.completedAt = completedAt;
    }

    @Override
    public final boolean equals(Object o) {
        if (this == o) {
            return true;
        }
        if (o == null || Hibernate.getClass(this) != Hibernate.getClass(o)) {
            return false;
        }
        EventDeliveryAttempt other = (EventDeliveryAttempt) o;
        return id != null && Objects.equals(id, other.id);
    }

    @Override
    public final int hashCode() {
        return Hibernate.getClass(this).hashCode();
    }
}
