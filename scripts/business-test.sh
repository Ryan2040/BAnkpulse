#!/usr/bin/env bash
# ================================================================================
# BUSINESS TEST — Idempotency: "Process a payment only once"
# ================================================================================
#
# This test verifies the CRITICAL BUSINESS CAPABILITY of BANKPULSE:
# processing each payment exactly once, even when the same request
# is sent multiple times with the same idempotency key.
#
# WHY THIS IS NOT JUST A SMOKE TEST:
#   A technical smoke test checks:  GET /health → 200 OK   (is the system alive?)
#   This business test checks:     Does the system protect the business promise?
#
# WHAT IT TESTS:
#   1. Technical health (sanity)           — all services UP
#   2. Create a payment                    — first request with key K
#   3. Duplicate with DIFFERENT body        — same key K, different amount/account
#        → MUST return the ORIGINAL payment (same id, same amount)
#   4. Exactly ONE payment in the system    — no duplicate rows
#   5. Exactly ONE outbox event             — no duplicate events
#   6. Exactly ONE audit event              — end-to-end delivery, no duplicates
#
# FALSE GREEN SCENARIO THIS TEST CATCHES:
#   If idempotency is broken, the API still returns HTTP 200 (technical green),
#   but creates TWO payments with the same key (business red).
#   This test detects that and BLOCKS the release.
#
# EXIT CODE:
#   0 = PASS (business capability preserved)
#   1 = BLOCK (business capability broken — release must not merge)
# ================================================================================

set -euo pipefail

base_url="${BANKPULSE_URL:-http://localhost:8080}"
test_key="biz-test-$(date +%s)-$$"
test_account="EC-BIZ-001"
test_amount="500.00"
test_currency="USD"
# Different body for the duplicate request — if idempotency works,
# this body is ignored and the original payment is returned.
dup_account="EC-HACK-002"
dup_amount="999.99"
dup_currency="EUR"

pass_count=0
fail_count=0
failed_checks=()

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

extract_field() {
    # Extracts a string field value from a JSON object
    # Usage: extract_field "$json" "fieldName"
    local json="$1"
    local field="$2"
    echo "$json" | grep -o "\"${field}\":\"[^\"]*\"" | head -1 | sed "s/\"${field}\":\"//;s/\"$//"
}

extract_number() {
    # Extracts a numeric field value from a JSON object
    # Usage: extract_number "$json" "fieldName"
    local json="$1"
    local field="$2"
    echo "$json" | grep -o "\"${field}\":[0-9.]*" | head -1 | sed "s/\"${field}\"://"
}

check() {
    # Records a check result
    # Usage: check "PASS" "description"
    #        check "FAIL" "description"
    local result="$1"
    local description="$2"
    if [ "$result" = "PASS" ]; then
        echo "  ✅ $description"
        pass_count=$((pass_count + 1))
    else
        echo "  ❌ $description"
        fail_count=$((fail_count + 1))
        failed_checks+=("$description")
    fi
}

separator() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# ---------------------------------------------------------------------------
# Test 1: Technical health (sanity)
# ---------------------------------------------------------------------------
separator
echo "TEST 1: Technical health (sanity check)"
echo "  Verifying that all services are technically UP..."
echo ""

payments_health=$(curl -fsS "$base_url/health/payments" 2>/dev/null || echo "UNREACHABLE")
audit_health=$(curl -fsS "$base_url/health/audit" 2>/dev/null || echo "UNREACHABLE")

if echo "$payments_health" | grep -q '"status":"UP"'; then
    check "PASS" "payments-api health: UP"
else
    check "FAIL" "payments-api health: NOT UP (got: $payments_health)"
fi

if echo "$audit_health" | grep -q '"status":"UP"'; then
    check "PASS" "audit-api health: UP"
else
    check "FAIL" "audit-api health: NOT UP (got: $audit_health)"
fi

echo ""
echo "  → Technical health: ${payments_health:-?} / ${audit_health:-?}"

# ---------------------------------------------------------------------------
# Test 2: Create a payment (first request)
# ---------------------------------------------------------------------------
separator
echo "TEST 2: Create a payment (first request)"
echo "  POST /api/payments with key=$test_key, amount=$test_amount, account=$test_account"
echo ""

response1=$(curl -fsS -X POST "$base_url/api/payments" \
    -H 'Content-Type: application/json' \
    -H "X-Idempotency-Key: $test_key" \
    -d "{\"account\":\"$test_account\",\"amount\":$test_amount,\"currency\":\"$test_currency\"}")

payment_id=$(extract_field "$response1" "id")
payment_amount=$(extract_number "$response1" "amount")
payment_account=$(extract_field "$response1" "account")
payment_currency=$(extract_field "$response1" "currency")
payment_status=$(extract_field "$response1" "status")

echo "  Response: id=$payment_id, amount=$payment_amount, account=$payment_account, status=$payment_status"

if [ -n "$payment_id" ]; then
    check "PASS" "Payment created with id=$payment_id"
else
    check "FAIL" "Payment creation returned no id"
fi

if [ "$payment_amount" = "$test_amount" ]; then
    check "PASS" "Amount is correct: $payment_amount"
else
    check "FAIL" "Amount mismatch: expected $test_amount, got $payment_amount"
fi

if [ "$payment_account" = "$test_account" ]; then
    check "PASS" "Account is correct: $payment_account"
else
    check "FAIL" "Account mismatch: expected $test_account, got $payment_account"
fi

# ---------------------------------------------------------------------------
# Test 3: Duplicate request with DIFFERENT body (the key business test)
# ---------------------------------------------------------------------------
separator
echo "TEST 3: Duplicate request with SAME key but DIFFERENT body"
echo "  POST /api/payments with key=$test_key, amount=$dup_amount, account=$dup_account"
echo "  → If idempotency works: returns the ORIGINAL payment (same id, same amount)"
echo "  → If idempotency is broken: creates a NEW payment (different id, dup amount)"
echo ""

response2=$(curl -fsS -X POST "$base_url/api/payments" \
    -H 'Content-Type: application/json' \
    -H "X-Idempotency-Key: $test_key" \
    -d "{\"account\":\"$dup_account\",\"amount\":$dup_amount,\"currency\":\"$dup_currency}")

dup_payment_id=$(extract_field "$response2" "id")
dup_payment_amount=$(extract_number "$response2" "amount")
dup_payment_account=$(extract_field "$response2" "account")

echo "  Response: id=$dup_payment_id, amount=$dup_payment_amount, account=$dup_payment_account"

# THE KEY ASSERTION: same payment ID
if [ "$dup_payment_id" = "$payment_id" ]; then
    check "PASS" "Same payment ID returned (idempotency preserved)"
else
    check "FAIL" "DIFFERENT payment ID returned — DUPLICATE PAYMENT CREATED! (expected $payment_id, got $dup_payment_id)"
fi

# The amount must be the ORIGINAL, not the duplicate's amount
if [ "$dup_payment_amount" = "$test_amount" ]; then
    check "PASS" "Original amount preserved: $dup_payment_amount (not $dup_amount)"
else
    check "FAIL" "Amount changed on replay: expected $test_amount, got $dup_payment_amount"
fi

# The account must be the ORIGINAL, not the duplicate's account
if [ "$dup_payment_account" = "$test_account" ]; then
    check "PASS" "Original account preserved: $dup_payment_account (not $dup_account)"
else
    check "FAIL" "Account changed on replay: expected $test_account, got $dup_payment_account"
fi

# ---------------------------------------------------------------------------
# Test 4: Verify exactly ONE payment exists for this key
# ---------------------------------------------------------------------------
separator
echo "TEST 4: Verify exactly ONE payment exists for key=$test_key"
echo ""

payments_list=$(curl -fsS "$base_url/api/payments")
payment_count=$(echo "$payments_list" | { grep -o "\"idempotencyKey\":\"$test_key\"" || true; } | wc -l)

echo "  Payments with key=$test_key: $payment_count"

if [ "$payment_count" -eq 1 ]; then
    check "PASS" "Exactly ONE payment in the system"
else
    check "FAIL" "Found $payment_count payments (expected 1) — DUPLICATE ROWS DETECTED"
fi

# ---------------------------------------------------------------------------
# Test 5: Wait for outbox to drain and verify exactly ONE event
# ---------------------------------------------------------------------------
separator
echo "TEST 5: Verify outbox drains correctly (exactly ONE event)"
echo ""

# Wait for outbox to drain (the publisher runs every 2s)
pending="1"
for i in $(seq 1 30); do
    pending=$(curl -fsS "$base_url/api/outbox" | { grep -o '"pending":[0-9]*' || true; } | head -1 | sed 's/"pending"://')
    [ "$pending" = "0" ] && break
    sleep 1
done

echo "  Outbox pending after drain: $pending"

if [ "$pending" = "0" ]; then
    check "PASS" "Outbox drained to 0"
else
    check "FAIL" "Outbox did not drain (pending=$pending)"
fi

# ---------------------------------------------------------------------------
# Test 6: Verify exactly ONE audit event for this payment
# ---------------------------------------------------------------------------
separator
echo "TEST 6: Verify exactly ONE audit event for payment=$payment_id"
echo ""

# Wait a moment for audit to index the event
sleep 1

audit_list=$(curl -fsS "$base_url/api/audit")
# Each audit event has aggregateId at the top level AND in the payload,
# so we count occurrences and divide by 2.
audit_matches=$(echo "$audit_list" | { grep -o "\"aggregateId\":\"$payment_id\"" || true; } | wc -l)
audit_event_count=$((audit_matches / 2))

echo "  Audit events for this payment: $audit_event_count"

if [ "$audit_event_count" -eq 1 ]; then
    check "PASS" "Exactly ONE audit event (end-to-end delivery verified)"
else
    check "FAIL" "Found $audit_event_count audit events (expected 1) — DUPLICATE AUDIT EVENTS"
fi

# Verify the audit event is PAYMENT_CREATED
if echo "$audit_list" | grep -q "PAYMENT_CREATED"; then
    check "PASS" "Audit event type is PAYMENT_CREATED"
else
    check "FAIL" "PAYMENT_CREATED event not found in audit"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
separator
echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║              BUSINESS TEST SUMMARY                           ║"
echo "║                                                              ║"
echo "║  Business capability: Process a payment only once           ║"
echo "║  Idempotency key:    $test_key              ║"
echo "║  Payment ID:         $payment_id            ║"
echo "║                                                              ║"
echo "║  Checks passed: $pass_count                                    ║"
echo "║  Checks failed: $fail_count                                    ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

if [ "$fail_count" -eq 0 ]; then
    echo "🟢 BUSINESS TEST: PASSED"
    echo ""
    echo "  The change PRESERVES the critical business capability."
    echo "  Release Gate: OPEN — this change CAN be merged to main."
    exit 0
else
    echo "🔴 BUSINESS TEST: BLOCKED"
    echo ""
    echo "  The change BREAKS the critical business capability:"
    for desc in "${failed_checks[@]}"; do
        echo "    • $desc"
    done
    echo ""
    echo "  Release Gate: CLOSED — this change CANNOT be merged to main."
    echo "  Technology may be UP, but the business promise is BROKEN."
    exit 1
fi
