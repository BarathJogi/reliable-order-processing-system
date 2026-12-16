package com.barathjogi.orderservice.domain;

public enum DeliveryOutcome {
    STARTED,
    SUCCESS,
    RETRYABLE_FAILURE,
    PERMANENT_FAILURE,
    ABANDONED
}
