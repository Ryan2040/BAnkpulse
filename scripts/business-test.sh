#!/usr/bin/env bash
# ============================================================
# BUSINESS TEST — Release Gate: idempotencia de pagos
# Verifica que el mismo X-Idempotency-Key nunca cree
# dos pagos distintos, aunque el body cambie en el reintento.
# Exit 0 = PASS  |  Exit 1 = BLOCK
# ============================================================
set -euo pipefail

BASE="${BANKPULSE_URL:-http://localhost:8080}"
KEY="biz-$(date +%s)-$$"
PASS=0; FAIL=0; ERRORS=()

ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
err() { echo "  ❌ $1"; FAIL=$((FAIL+1)); ERRORS+=("$1"); }
sep() { echo ""; echo "────────────────────────────────────────"; }

# ── helpers ──────────────────────────────────────────────
field() { echo "$1" | grep -o "\"$2\":\"[^\"]*\"" | head -1 | sed "s/\"$2\":\"//;s/\"$//"; }
num()   { echo "$1" | grep -o "\"$2\":[0-9.]*"   | head -1 | sed "s/\"$2\"://"; }

# ── 1. Health ─────────────────────────────────────────────
sep; echo "TEST 1 — Health"
H1=$(curl -fsS "$BASE/health/payments" 2>/dev/null || echo "DOWN")
H2=$(curl -fsS "$BASE/health/audit"    2>/dev/null || echo "DOWN")
echo "$H1" | grep -q '"status":"UP"' && ok "payments-api UP" || err "payments-api NOT UP"
echo "$H2" | grep -q '"status":"UP"' && ok "audit-api UP"    || err "audit-api NOT UP"

# ── 2. Primer pago ────────────────────────────────────────
sep; echo "TEST 2 — Crear pago (key=$KEY)"
R1=$(curl -fsS -X POST "$BASE/api/payments" \
  -H 'Content-Type: application/json' \
  -H "X-Idempotency-Key: $KEY" \
  -d '{"account":"EC-BIZ-001","amount":500.00,"currency":"USD"}')
ID1=$(field "$R1" "id"); AMT1=$(num "$R1" "amount")
[ -n "$ID1" ] && ok "Pago creado id=$ID1" || err "No se obtuvo id"
[ "$AMT1" = "500.00" ] && ok "Monto correcto 500.00" || err "Monto incorrecto: $AMT1"

# ── 3. Reintento con body diferente (prueba de negocio) ───
sep; echo "TEST 3 — Reintento mismo KEY, body diferente (idempotencia)"
R2=$(curl -fsS -X POST "$BASE/api/payments" \
  -H 'Content-Type: application/json' \
  -H "X-Idempotency-Key: $KEY" \
  -d '{"account":"EC-HACK-002","amount":999.99,"currency":"EUR"}')
ID2=$(field "$R2" "id"); AMT2=$(num "$R2" "amount")
[ "$ID2" = "$ID1" ]    && ok "Mismo ID devuelto (idempotencia OK)" || err "ID diferente: pago duplicado ($ID1 vs $ID2)"
[ "$AMT2" = "500.00" ] && ok "Monto original preservado"           || err "Monto cambió a $AMT2"

# ── 4. Solo 1 fila en BD ──────────────────────────────────
sep; echo "TEST 4 — Solo UN pago en el sistema"
COUNT=$(curl -fsS "$BASE/api/payments" | { grep -o "\"idempotencyKey\":\"$KEY\"" || true; } | wc -l | tr -d ' ')
[ "$COUNT" -eq 1 ] && ok "Exactamente 1 pago" || err "Encontrados $COUNT pagos (esperado 1)"

# ── 5. Outbox drena ───────────────────────────────────────
sep; echo "TEST 5 — Outbox drena a 0"
PEND="1"
for _ in $(seq 1 30); do
  PEND=$(curl -fsS "$BASE/api/outbox" | { grep -o '"pending":[0-9]*' || true; } | head -1 | sed 's/"pending"://')
  [ "$PEND" = "0" ] && break; sleep 1
done
[ "$PEND" = "0" ] && ok "Outbox en 0" || err "Outbox no drenó (pending=$PEND)"

# ── 6. Exactamente 1 evento de auditoría ─────────────────
sep; echo "TEST 6 — Un solo evento de auditoría"
sleep 1
AUDIT=$(curl -fsS "$BASE/api/audit")
MATCHES=$(echo "$AUDIT" | { grep -o "\"aggregateId\":\"$ID1\"" || true; } | wc -l | tr -d ' ')
ACOUNT=$((MATCHES / 2))
[ "$ACOUNT" -eq 1 ] && ok "1 evento audit"          || err "Audit eventos: $ACOUNT (esperado 1)"
echo "$AUDIT" | grep -q "PAYMENT_CREATED" && ok "Tipo PAYMENT_CREATED" || err "PAYMENT_CREATED no encontrado"

# ── Resumen ───────────────────────────────────────────────
sep; echo ""
echo "Checks OK: $PASS  |  Checks FAIL: $FAIL"
echo ""
if [ "$FAIL" -eq 0 ]; then
  echo "🟢 RELEASE GATE: PASS — idempotencia preservada"
  exit 0
else
  echo "🔴 RELEASE GATE: BLOCKED"
  for E in "${ERRORS[@]}"; do echo "   • $E"; done
  exit 1
fi
