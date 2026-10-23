#!/usr/bin/env bash
# ================================================================================
# FALSO VERDE — Apply / Revert the subtle idempotency break
# ================================================================================
#
# This script demonstrates the "falso verde" scenario by introducing a SUBTLE
# bug in the idempotency mechanism of payments-api.
#
# THE SUBTLE BREAK:
#   Instead of removing idempotency entirely (which the smoke test would catch),
#   the break changes the dedup key from "idempotencyKey" to
#   "idempotencyKey + request.amount()".
#
#   This means:
#   - Same key + SAME body  (same amount) → same lookup key → finds existing →
#     returns it. Smoke test PASSES (technical green).
#   - Same key + DIFFERENT body (different amount) → different lookup key →
#     does NOT find existing → creates a NEW payment. Business test FAILS
#     (business red). This is the FALSO VERDE.
#
#   The API returns HTTP 200 for all requests. Health checks are UP.
#   Containers are running. But a duplicate payment is created when the
#   body changes on retry — which should NOT happen with correct idempotency.
#
# WHY THE SMOKE TEST DOESN'T CATCH THIS:
#   smoke.sh sends the SAME body twice with the same key. Because the amount
#   is the same, the lookup key is the same, and the existing payment is found.
#   The smoke test's `cmp` passes. The system looks technically green.
#
# WHY THE BUSINESS TEST CATCHES THIS:
#   business-test.sh sends a DIFFERENT body (different amount) with the same
#   key. Because the amount changed, the lookup key changed, and no existing
#   payment is found. A NEW payment is created → DUPLICATE DETECTED.
#
# Usage:
#   bash scripts/falso-verde.sh apply    # Introduce the subtle bug
#   bash scripts/falso-verde.sh revert   # Fix the bug
#   bash scripts/falso-verde.sh status   # Check current state
#
# After applying, rebuild the stack:
#   docker compose down -v
#   docker compose up --build -d --wait
#   bash scripts/smoke-v2.sh            → should PASS (technical green)
#   bash scripts/business-test.sh       → should FAIL (business red = FALSO VERDE)
#
# After reverting, rebuild the stack:
#   docker compose down -v
#   docker compose up --build -d --wait
#   bash scripts/business-test.sh       → should PASS
# ================================================================================

set -euo pipefail

SERVICE_FILE="services/payments-api/src/main/java/com/bankpulse/payments/PaymentService.java"
ENTITY_FILE="services/payments-api/src/main/java/com/bankpulse/payments/Payment.java"

action="${1:-status}"

case "$action" in
    apply)
        echo "🔴 Applying FALSO VERDE — subtle idempotency break..."
        echo ""
        echo "  Bug: dedup key changed from 'idempotencyKey' to 'idempotencyKey + amount'"
        echo "  Effect: same key + different body → creates duplicate payment"
        echo ""

        # 1. Change the lookup to include the amount in the dedup key
        if grep -qF "findByIdempotencyKey(idempotencyKey).orElseGet" "$SERVICE_FILE"; then
            sed -i 's/findByIdempotencyKey(idempotencyKey).orElseGet/findByIdempotencyKey(idempotencyKey + request.amount()).orElseGet/' "$SERVICE_FILE"
            echo "  ✗ PaymentService.create() — lookup now uses key+amount instead of key only"
        else
            echo "  ! PaymentService already broken (subtle break not found or already applied)"
        fi

        # 2. Change persist to store the same composite key
        if grep -qF "new Payment(UUID.randomUUID().toString(), idempotencyKey," "$SERVICE_FILE"; then
            sed -i 's/new Payment(UUID.randomUUID().toString(), idempotencyKey,/new Payment(UUID.randomUUID().toString(), idempotencyKey + request.amount(),/' "$SERVICE_FILE"
            echo "  ✗ PaymentService.persist() — stored key now includes amount"
        else
            echo "  ! persist already broken (composite key not found or already applied)"
        fi

        echo ""
        echo "FALSO VERDE applied."
        echo ""
        echo "  What happens now:"
        echo "    - smoke.sh  (same body, same key)  → PASS (same lookup key → finds existing)"
        echo "    - business-test.sh (diff body, same key) → FAIL (diff lookup key → new payment)"
        echo ""
        echo "  Rebuild to see the effect:"
        echo "    docker compose down -v && docker compose up --build -d --wait"
        echo "    bash scripts/smoke-v2.sh          → PASS (technical green)"
        echo "    bash scripts/business-test.sh     → FAIL (business red = FALSO VERDE)"
        ;;

    revert)
        echo "🟢 Reverting FALSO VERDE — restoring correct idempotency..."
        echo ""

        # 1. Restore the lookup to use key only
        if grep -qF "findByIdempotencyKey(idempotencyKey + request.amount()).orElseGet" "$SERVICE_FILE"; then
            sed -i 's/findByIdempotencyKey(idempotencyKey + request.amount()).orElseGet/findByIdempotencyKey(idempotencyKey).orElseGet/' "$SERVICE_FILE"
            echo "  ✓ PaymentService.create() — lookup restored to key only"
        else
            echo "  ! PaymentService already correct (lookup uses key only)"
        fi

        # 2. Restore persist to store the original key
        if grep -qF "new Payment(UUID.randomUUID().toString(), idempotencyKey + request.amount()," "$SERVICE_FILE"; then
            sed -i 's/new Payment(UUID.randomUUID().toString(), idempotencyKey + request.amount(),/new Payment(UUID.randomUUID().toString(), idempotencyKey,/' "$SERVICE_FILE"
            echo "  ✓ PaymentService.persist() — stored key restored to key only"
        else
            echo "  ! persist already correct (stores key only)"
        fi

        echo ""
        echo "FALSO VERDE reverted. Idempotency is RESTORED."
        echo "  Rebuild to verify:"
        echo "    docker compose down -v && docker compose up --build -d --wait"
        echo "    bash scripts/business-test.sh  → should PASS"
        ;;

    status)
        echo "FALSO VERDE status check:"
        echo ""

        # Check if the lookup uses key+amount (broken) or key only (correct)
        if grep -qF "findByIdempotencyKey(idempotencyKey + request.amount()).orElseGet" "$SERVICE_FILE"; then
            echo "  PaymentService.create(): ✗ BROKEN — lookup uses key+amount (falso verde active)"
        elif grep -qF "findByIdempotencyKey(idempotencyKey).orElseGet" "$SERVICE_FILE"; then
            echo "  PaymentService.create(): ✓ CORRECT — lookup uses key only (idempotency preserved)"
        else
            echo "  PaymentService.create(): ? UNKNOWN — pattern not recognized"
        fi

        # Check if persist stores key+amount (broken) or key only (correct)
        if grep -qF "new Payment(UUID.randomUUID().toString(), idempotencyKey + request.amount()," "$SERVICE_FILE"; then
            echo "  PaymentService.persist(): ✗ BROKEN — stores key+amount (falso verde active)"
        elif grep -qF "new Payment(UUID.randomUUID().toString(), idempotencyKey," "$SERVICE_FILE"; then
            echo "  PaymentService.persist(): ✓ CORRECT — stores key only (idempotency preserved)"
        else
            echo "  PaymentService.persist(): ? UNKNOWN — pattern not recognized"
        fi
        ;;

    *)
        echo "Usage: bash scripts/falso-verde.sh [apply|revert|status]"
        exit 1
        ;;
esac
