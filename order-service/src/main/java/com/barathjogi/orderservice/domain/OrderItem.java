package com.barathjogi.orderservice.domain;

import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.FetchType;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.JoinColumn;
import jakarta.persistence.ManyToOne;
import jakarta.persistence.Table;
import org.hibernate.Hibernate;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.Objects;
import java.util.UUID;

/**
 * Immutable purchase-history line item for a placed order.
 * Application-level immutability is enforced via {@code updatable = false} mappings
 * and the absence of mutators; this does not prohibit direct out-of-band SQL changes.
 */
@Entity
@Table(name = "order_items")
public class OrderItem {

    @Id
    @GeneratedValue(strategy = GenerationType.UUID)
    @Column(name = "id", nullable = false, updatable = false)
    private UUID id;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "order_id", nullable = false, updatable = false)
    private Order order;

    @ManyToOne(fetch = FetchType.LAZY, optional = false)
    @JoinColumn(name = "product_id", nullable = false, updatable = false)
    private Product product;

    @Column(name = "product_name_snapshot", nullable = false, length = 200, updatable = false)
    private String productNameSnapshot;

    @Column(name = "sku_snapshot", nullable = false, length = 64, updatable = false)
    private String skuSnapshot;

    @Column(name = "unit_price", nullable = false, precision = 19, scale = 2, updatable = false)
    private BigDecimal unitPrice;

    @Column(name = "quantity", nullable = false, updatable = false)
    private Integer quantity;

    @Column(name = "line_total", nullable = false, precision = 19, scale = 2, updatable = false)
    private BigDecimal lineTotal;

    protected OrderItem() {
    }

    public OrderItem(
            Order order,
            Product product,
            String productNameSnapshot,
            String skuSnapshot,
            BigDecimal unitPrice,
            Integer quantity
    ) {
        this.order = Objects.requireNonNull(order, "order must not be null");
        this.product = Objects.requireNonNull(product, "product must not be null");
        this.productNameSnapshot = Objects.requireNonNull(productNameSnapshot, "productNameSnapshot must not be null");
        this.skuSnapshot = Objects.requireNonNull(skuSnapshot, "skuSnapshot must not be null");
        BigDecimal normalizedUnitPrice = Objects.requireNonNull(unitPrice, "unitPrice must not be null")
                .setScale(2, RoundingMode.UNNECESSARY);
        Integer validQty = Objects.requireNonNull(quantity, "quantity must not be null");
        if (validQty <= 0) {
            throw new IllegalArgumentException("quantity must be positive");
        }
        this.unitPrice = normalizedUnitPrice;
        this.quantity = validQty;
        this.lineTotal = normalizedUnitPrice.multiply(BigDecimal.valueOf(validQty))
                .setScale(2, RoundingMode.UNNECESSARY);
    }

    public UUID getId() {
        return id;
    }

    public Order getOrder() {
        return order;
    }

    public Product getProduct() {
        return product;
    }

    public String getProductNameSnapshot() {
        return productNameSnapshot;
    }

    public String getSkuSnapshot() {
        return skuSnapshot;
    }

    public BigDecimal getUnitPrice() {
        return unitPrice;
    }

    public Integer getQuantity() {
        return quantity;
    }

    public BigDecimal getLineTotal() {
        return lineTotal;
    }

    @Override
    public final boolean equals(Object o) {
        if (this == o) {
            return true;
        }
        if (o == null || Hibernate.getClass(this) != Hibernate.getClass(o)) {
            return false;
        }
        OrderItem other = (OrderItem) o;
        return id != null && Objects.equals(id, other.id);
    }

    @Override
    public final int hashCode() {
        return Hibernate.getClass(this).hashCode();
    }
}
