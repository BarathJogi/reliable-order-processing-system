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
@Table(name = "dead_letter_events")
public class DeadLetterEvent {

    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    @Column(name = "id", nullable = false, updatable = false)
    private UUID id;

    @Column(name = "outbox_event_id", nullable = false, updatable = false)
    private UUID outboxEventId;

    @Column(name = "delivery_cycle", nullable = false, updatable = false)
    private Integer deliveryCycle;

    @Column(name = "failure_reason", columnDefinition = "text", nullable = false, updatable = false)
    private String failureReason;

    @Column(name = "total_attempts", nullable = false, updatable = false)
    private Integer totalAttempts;

    @Enumerated(EnumType.STRING)
    @Column(name = "status", nullable = false, length = 32)
    private DeadLetterStatus status;

    @Column(name = "dead_lettered_at", nullable = false, updatable = false)
    private Instant deadLetteredAt;

    @Column(name = "replayed_at")
    private Instant replayedAt;

    protected DeadLetterEvent() {
    }

    public DeadLetterEvent(
            UUID outboxEventId,
            Integer deliveryCycle,
            String failureReason,
            Integer totalAttempts,
            Instant deadLetteredAt
    ) {
        this.outboxEventId = Objects.requireNonNull(outboxEventId, "outboxEventId must not be null");
        this.deliveryCycle = Objects.requireNonNull(deliveryCycle, "deliveryCycle must not be null");
        this.failureReason = Objects.requireNonNull(failureReason, "failureReason must not be null");
        this.totalAttempts = Objects.requireNonNull(totalAttempts, "totalAttempts must not be null");
        this.status = DeadLetterStatus.OPEN;
        this.deadLetteredAt = Objects.requireNonNull(deadLetteredAt, "deadLetteredAt must not be null");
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

    public String getFailureReason() {
        return failureReason;
    }

    public Integer getTotalAttempts() {
        return totalAttempts;
    }

    public DeadLetterStatus getStatus() {
        return status;
    }

    public void setStatus(DeadLetterStatus status) {
        this.status = Objects.requireNonNull(status, "status must not be null");
    }

    public Instant getDeadLetteredAt() {
        return deadLetteredAt;
    }

    public Instant getReplayedAt() {
        return replayedAt;
    }

    public void setReplayedAt(Instant replayedAt) {
        this.replayedAt = replayedAt;
    }

    @Override
    public final boolean equals(Object o) {
        if (this == o) {
            return true;
        }
        if (o == null || Hibernate.getClass(this) != Hibernate.getClass(o)) {
            return false;
        }
        DeadLetterEvent other = (DeadLetterEvent) o;
        return id != null && Objects.equals(id, other.id);
    }

    @Override
    public final int hashCode() {
        return Hibernate.getClass(this).hashCode();
    }
}
