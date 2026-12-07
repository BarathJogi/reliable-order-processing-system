package com.barathjogi.orderservice.domain;

public enum OutboxStatus {
    PENDING,
    IN_PROGRESS,
    SENT,
    FAILED,
    DEAD_LETTER
}
