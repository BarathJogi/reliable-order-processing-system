package com.barathjogi.orderservice.domain;

public enum OutboxStatus {
    PENDING,
    IN_PROGRESS,
    PROCESSED,
    DEAD_LETTERED
}
