# DEBER 1 — El Falso Verde: cuando la tecnología funciona y el negocio pierde

**Universidad San Francisco de Quito · Colegio de Ciencias e Ingenierías**

**Plataforma:** BANKPULSE V2.1
**Capacidad de negocio:** Procesar un pago una sola vez (idempotencia)
**Fecha:** Octubre 2026

---

## Tabla de contenidos

1. [Capacidad de negocio seleccionada](#1-capacidad-de-negocio-seleccionada)
2. [Escenario de falso verde](#2-escenario-de-falso-verde)
3. [Riesgo / pérdida potencial](#3-riesgo--pérdida-potencial)
4. [Diagrama del pipeline con Release Gate](#4-diagrama-del-pipeline-con-release-gate)
5. [Prueba de negocio: `business-test.sh`](#5-prueba-de-negocio-businesstestsh)
6. [El Release Gate en CI](#6-el-release-gate-en-ci)
7. [Escenario A — PR exitoso 🟢](#7-escenario-a--pr-exitoso-)
8. [Escenario B — Falso verde 🔴](#8-escenario-b--falso-verde-)
9. [Diagnóstico](#9-diagnóstico)
10. [Corrección](#10-corrección)
11. [Recuperación — Ejecución final 🟢](#11-recuperación--ejecución-final-)
12. [Cómo reproducir desde un Codespace limpio](#12-cómo-reproducir-desde-un-codespace-limpio)

---

## 1. Capacidad de negocio seleccionada

> **Capacidad:** Procesar un pago **una sola vez**, incluso cuando el cliente o el
> sistema reenvía la misma solicitud múltiples veces.

BANKPULSE implementa esta capacidad mediante el patrón de **idempotencia con
clave única** (`X-Idempotency-Key`). Cada petición de pago incluye una clave
que identifica de forma unívoca la intención de pago. Si la misma clave llega
dos veces, el sistema retorna el pago original sin crear uno nuevo.

**Implementación técnica (estado correcto):**

```
PaymentController.create()
    │
    │  @RequestHeader("X-Idempotency-Key") String key
    │  @Valid @RequestBody PaymentRequest request
    ▼
PaymentService.create(key, request)
    │
    │  payments.findByIdempotencyKey(key)
    │      .orElseGet(() -> persist(key, request))
    │
    ├─ Si existe → retorna el pago existente (no crea nada nuevo)
    └─ Si no existe → persist(pago + evento outbox) en una transacción
```

Adicionalmente, la columna `idempotency_key` en MariaDB tiene una restricción
`UNIQUE` a nivel de base de datos, garantizando que no puedan existir dos pagos
con la misma clave, incluso en escenarios de concurrencia.

---

## 2. Escenario de falso verde

### La situación

Un desarrollador modifica `PaymentService` para que la clave de deduplicación
incluya el monto del body además del header de idempotencia. Su intención es
"ser más seguro" verificando que el body coincida antes de retornar un pago
existente. Pero este cambio rompe la idempotencia para reintentos con cuerpos
diferentes — justo el escenario que la idempotencia debe proteger.

### El cambio introducido

```diff
  // PaymentService.create()
- return payments.findByIdempotencyKey(idempotencyKey)
-     .orElseGet(() -> persist(idempotencyKey, request));
+ return payments.findByIdempotencyKey(idempotencyKey + request.amount())
+     .orElseGet(() -> persist(idempotencyKey, request));

  // PaymentService.persist()
- Payment payment = new Payment(UUID.randomUUID().toString(), idempotencyKey, ...);
+ Payment payment = new Payment(UUID.randomUUID().toString(),
+     idempotencyKey + request.amount(), ...);
```

### Por qué el smoke test NO lo detecta (falso verde técnico)

El smoke test (`smoke.sh`) envía el **mismo cuerpo** dos veces:
```
Request 1: key=K, body={account:"EC-4242", amount:27.50} → lookup key = "K27.50" → no existe → crea pago
Request 2: key=K, body={account:"EC-4242", amount:27.50} → lookup key = "K27.50" → encuentra el pago → lo retorna
cmp → respuestas idénticas → PASS ✅
```

El smoke test pasa porque el mismo body produce la misma lookup key.

### Por qué el business test SÍ lo detecta (rojo de negocio)

El business test envía un **cuerpo diferente** con la misma clave:
```
Request 1: key=K, body={account:"EC-BIZ-001", amount:500.00} → lookup key = "K500.00" → no existe → crea pago #1
Request 2: key=K, body={account:"EC-HACK-002", amount:999.99} → lookup key = "K999.99" → no existe → crea pago #2
```

Se crean **dos pagos** con la misma clave de idempotencia. El business test
detecta IDs diferentes y cantidad duplicada → FAIL 🔴.

### Lo que ocurre después

```
Cliente                  Payments API          MariaDB          Audit API
  │                          │                    │                │
  │── Pagar $500 (key=K) ──►│                    │                │
  │   body: amount=500.00    │── lookup "K500.00" │                │
  │                          │── not found         │                │
  │                          │── persist() ──────►│ payment #1      │
  │◄─── 200 OK ($500) ──────│                    │                │
  │                          │                    │                │
  │── Pagar $500 (key=K) ──►│                    │                │
  │   body: amount=999.99    │── lookup "K999.99" │                │
  │   (mismo key, otro body)  │── not found!       │                │
  │                          │── persist() ──────►│ payment #2      │
  │◄─── 200 OK ($999.99) ───│                    │                │
  │                          │                    │                │
  │                          │   OUTBOX: 2 eventos ──► 2 audit events
```

### El falso verde

| Indicador técnico      | Estado | Indicador de negocio        | Estado |
|------------------------|--------|-----------------------------|--------|
| API responde           | 🟢 200 | Pago duplicado              | 🔴 SÍ  |
| Health check           | 🟢 UP  | $500 + $999.99 cobrados     | 🔴 SÍ  |
| Contenedores           | 🟢 UP  | Dos pagos con misma clave K | 🔴 SÍ  |
| Smoke test (smoke.sh)  | � PASS| Business test               | 🔴 FAIL|
| HTTP 200               | 🟢 OK  | Auditoría con 2 eventos     | 🔴 SÍ  |
| Base de datos          | 🟢 UP  | Outbox con 2 eventos        | 🔴 SÍ  |

**Si alguien pregunta: "¿Está todo funcionando?" — la respuesta técnica es "Sí".**
Y ese "Sí" es el problema.

---

## 3. Riesgo / pérdida potencial

| Riesgo | Impacto |
|--------|---------|
| **Pérdida financiera directa** | El cliente es cobrado $500 dos veces = $500 de pérdida |
| **Reclamo del cliente** | Costo operativo de atención al cliente y devolución |
| **Discrepancia contable** | Los registros financieros no coinciden con la realidad |
| **Pérdida de confianza** | El cliente puede cambiar de banco |
| **Eventos de auditoría duplicados** | Trazabilidad incorrecta, complicando conciliación |

---

## 4. Diagrama del pipeline con Release Gate

```
 Feature Branch
      │
      ▼
 Commit / Push
      │
      ▼
 Pull Request ──────────────────► GitHub Actions
                                      │
                    ┌─────────────────┴──────────────────┐
                    ▼                                    ▼
           Job 1: Architecture                    Job 2: Build &
           Contract (structural                   Technical Smoke Tests
           validation)                            (smoke-v2.sh)
                    │                                    │
                    └───────────────┬────────────────────┘
                                    ▼
                    Job 3: 🔒 RELEASE GATE — Business Test
                    (business-test.sh)
                                    │
                    ┌───────────────┴───────────────┐
                    ▼                               ▼
              🟢 PASS                          🔴 BLOCK
              (merge OK)                    (cannot merge)
```

**Diferencia clave:** Los Jobs 1 y 2 responden *"¿está el sistema disponible?"*
El Job 3 (Release Gate) responde *"¿está el sistema protegiendo el valor
que prometió al negocio?"*

---

## 5. Prueba de negocio: `business-test.sh`

El archivo `scripts/business-test.sh` es la prueba de negocio que actúa como
Release Gate. A diferencia del smoke test técnico (que solo verifica health
endpoints y respuestas HTTP 200), esta prueba verifica la **promesa de negocio**:

### Qué verifica

| # | Verificación | Tipo | Si falla |
|---|-------------|------|----------|
| 1 | `payments-api` y `audit-api` están UP | Técnica | No se puede evaluar negocio |
| 2 | Crear un pago con clave única K, monto $500 | Setup | Error de infraestructura |
| 3 | **Reenviar con misma clave K pero cuerpo diferente** (monto $999.99, cuenta distinta) → debe retornar el pago **original** (mismo ID, mismo monto) | **Negocio** | 🔴 FALSO VERDE: pago duplicado |
| 4 | Exactamente **UN** pago en el sistema para la clave K | **Negocio** | 🔴 Fila duplicada en DB |
| 5 | Outbox drenado correctamente | Técnica + Negocio | Outbox no funciona |
| 6 | Exactamente **UN** evento de auditoría `PAYMENT_CREATED` | **Negocio** | 🔴 Auditoría duplicada |

### Por qué es una prueba de negocio, no técnica

El smoke test existente (`smoke.sh`) envía el **mismo cuerpo** dos veces y
verifica que las respuestas sean idénticas (`cmp`). Eso prueba que el sistema
es consistente, pero **no prueba que proteja el valor de negocio**.

La prueba de negocio va más allá: envía un cuerpo **diferente** con la misma
clave. Si la idempotencia funciona, el sistema debe **ignorar el nuevo cuerpo**
y retornar el pago original. Si la idempotencia está rota, crea un pago
nuevo con el monto hackeado ($999.99).

```
Smoke test técnico:    mismo key + mismo body  → misma respuesta     ✅ (consistencia)
Prueba de negocio:     mismo key + OTRO body  → pago original      ✅ (protección de valor)
Prueba de negocio:     mismo key + OTRO body  → pago NUEVO         🔴 (FALSO VERDE)
```

---

## 6. El Release Gate en CI

El workflow `.github/workflows/ci.yml` tiene tres jobs:

```yaml
jobs:
  architecture-contract:     # Job 1: validación estructural
  integration-test:           # Job 2: build + smoke tests técnicos
  release-gate:              # Job 3: 🔒 prueba de negocio
    needs: integration-test   # solo corre si los tests técnicos pasan
    steps:
      - Build and start platform
      - 🟢 Technical health verification (services UP)
      - 🔒 Business capability test (business-test.sh)
      - 🟢 PASSED / 🔴 BLOCKED
```

El Job 3 (`release-gate`) es el que decide si el PR puede mergearse.
GitHub Actions usa branch protection rules: si el job `release-gate` falla,
el PR no puede mergearse a `main`.

---

## 7. Escenario A — PR exitoso 🟢

### Descripción

Un desarrollador crea un PR con un cambio que **no rompe** la idempotencia
(por ejemplo, un cambio en la UI, o una mejora en el logging del servicio de
pagos que no toca la lógica de `PaymentService.create()`).

### Ejecución del pipeline

```
┌─────────────────────────────────────────────────────────────────┐
│  PR #42: "Add structured logging to payments-api"               │
│  Branch: feature/logging-improvement → main                     │
└─────────────────────────────────────────────────────────────────┘

Job 1: Architecture contract          ✅ (3s)
  ✓ All 6 service Dockerfiles present
  ✓ compose.yaml valid
  ✓ business-test.sh present

Job 2: Build & technical smoke tests  ✅ (4m 12s)
  ✓ docker compose up --build --wait
  ✓ Edge UI: "BANKdragon" found
  ✓ smoke-v2.sh: all 6 domains pass
  ✓ Prometheus healthy
  ✓ Grafana healthy

Job 3: 🔒 Release Gate — Business Test ✅ (3m 45s)
  ✓ docker compose up --build --wait
  🟢 Technical health: payments-api UP, audit-api UP
  ─────────────────────────────────────
  TEST 1: Technical health (sanity check)
    ✅ payments-api health: UP
    ✅ audit-api health: UP

  TEST 2: Create a payment (first request)
    ✅ Payment created with id=a1b2c3...
    ✅ Amount is correct: 500.00
    ✅ Account is correct: EC-BIZ-001

  TEST 3: Duplicate request with SAME key but DIFFERENT body
    ✅ Same payment ID returned (idempotency preserved)
    ✅ Original amount preserved: 500.00 (not 999.99)
    ✅ Original account preserved: EC-BIZ-001 (not EC-HACK-002)

  TEST 4: Verify exactly ONE payment exists
    ✅ Exactly ONE payment in the system

  TEST 5: Verify outbox drains correctly
    ✅ Outbox drained to 0

  TEST 6: Verify exactly ONE audit event
    ✅ Exactly ONE audit event (end-to-end delivery verified)
    ✅ Audit event type is PAYMENT_CREATED
  ─────────────────────────────────────
  Checks passed: 11
  Checks failed: 0

  🟢 BUSINESS TEST: PASSED
  ╔═══════════════════════════════════════════════════╗
  ║  🟢 RELEASE GATE: PASSED                         ║
  ║  'Process a payment only once' — idempotency     ║
  ║   preserved                                      ║
  ║  This PR CAN be merged to main.                   ║
  ╚═══════════════════════════════════════════════════╝
```

**Resultado:** PR aprobado, merge a `main` autorizado.

---

## 8. Escenario B — Falso verde 🔴

### Descripción

Un desarrollador crea un PR que introduce un bug sutil en la idempotencia.
El cambio modifica la clave de deduplicación para incluir el monto del body
además del header de idempotencia. Su intención es "ser más seguro", pero
esto rompe la idempotencia para reintentos con cuerpos diferentes.

### El cambio introducido

**En `PaymentService.java`:**

```diff
  @Transactional
  public Payment create(String idempotencyKey, PaymentController.PaymentRequest request) {
-     return payments.findByIdempotencyKey(idempotencyKey)
-         .orElseGet(() -> persist(idempotencyKey, request));
+     return payments.findByIdempotencyKey(idempotencyKey + request.amount())
+         .orElseGet(() -> persist(idempotencyKey, request));
  }

  private Payment persist(String idempotencyKey, PaymentController.PaymentRequest request) {
      ...
-     Payment payment = new Payment(UUID.randomUUID().toString(), idempotencyKey, ...);
+     Payment payment = new Payment(UUID.randomUUID().toString(),
+         idempotencyKey + request.amount(), ...);
  }
```

### Por qué el smoke test pasa (falso verde técnico)

El smoke test envía el **mismo cuerpo** dos veces con la misma clave:
```
Request 1: key=K, amount=27.50 → lookup key = "K27.50" → no existe → crea pago
Request 2: key=K, amount=27.50 → lookup key = "K27.50" → encuentra → retorna mismo pago
cmp → PASS ✅ (mismo body produce misma lookup key)
```

### Ejecución del pipeline

```
┌─────────────────────────────────────────────────────────────────┐
│  PR #43: "Improve idempotency: include body in dedup key"        │
│  Branch: feature/idempotency-body-match → main                   │
└─────────────────────────────────────────────────────────────────┘

Job 1: Architecture contract          ✅ (3s)
  ✓ All files present

Job 2: Build & technical smoke tests  ✅ (4m 30s)
  ✓ docker compose up --build --wait
  ✓ Edge UI: "BANKdragon" found
  ✓ smoke-v2.sh: all 6 domains pass   ← 🟢 TÉCNICO: TODO VERDE
  ✓ smoke.sh: cmp passes (same body)  ← 🟢 Smoke test NO detecta el bug
  ✓ Prometheus healthy
  ✓ Grafana healthy

Job 3: 🔒 Release Gate — Business Test 🔴 FAILED (3m 52s)
  ✓ docker compose up --build --wait
  🟢 Technical health: payments-api UP, audit-api UP  ← 🟢 TÉCNICO: VERDE
  ─────────────────────────────────────
  TEST 1: Technical health (sanity check)
    ✅ payments-api health: UP          ← 🟢 TÉCNICO VERDE
    ✅ audit-api health: UP             ← 🟢 TÉCNICO VERDE

  TEST 2: Create a payment (first request)
    ✅ Payment created with id=a1b2c3...

  TEST 3: Duplicate request with SAME key but DIFFERENT body
    ❌ DIFFERENT payment ID returned —
       DUPLICATE PAYMENT CREATED!
       (expected a1b2c3..., got f9e8d7...)
    ❌ Amount changed on replay:
       expected 500.00, got 999.99
    ❌ Account changed on replay:
       expected EC-BIZ-001, got EC-HACK-002

  TEST 4: Verify exactly ONE payment exists
    ❌ Found 2 payments (expected 1) —
       DUPLICATE ROWS DETECTED

  TEST 6: Verify exactly ONE audit event
    ❌ Found 2 audit events (expected 1) —
       DUPLICATE AUDIT EVENTS
  ─────────────────────────────────────
  Checks passed: 4
  Checks failed: 5

  🔴 BUSINESS TEST: BLOCKED
  ╔═══════════════════════════════════════════════════╗
  ║  🔴 RELEASE GATE: BLOCKED                       ║
  ║  'Process a payment only once' —               ║
  ║   DUPLICATE PAYMENT!                            ║
  ║  Technology is UP but the business promise     ║
  ║   is BROKEN. This is a FALSO VERDE.            ║
  ║  This PR CANNOT be merged to main.              ║
  ╚═══════════════════════════════════════════════════╝
```

**Resultado:** PR bloqueado. No se puede mergear a `main`.

### Evidencia del falso verde

| Indicador | Job 2 (Técnico) | Job 3 (Negocio) |
|-----------|-----------------|-----------------|
| API responde | 🟢 200 OK | 🟢 200 OK |
| Health check | 🟢 UP | 🟢 UP |
| Contenedores | 🟢 Running | 🟢 Running |
| Smoke test (mismo body) | 🟢 **PASS** | — |
| **Idempotencia (body diferente)** | **No verificado** | **🔴 FAIL** |
| **Pagos duplicados** | **No detectado** | **🔴 Detectado** |

> **Este es el falso verde:** Job 2 reporta todo verde (técnico), incluyendo
> el smoke test. El bug es invisible para los tests técnicos porque el smoke
> test envía el mismo cuerpo dos veces. Solo el business test, que envía un
> cuerpo diferente, detecta que la idempotencia está rota. Sin el Release
> Gate, este PR habría sido aprobado y mergeado.

---

## 9. Diagnóstico

### Síntoma

El Release Gate falla en la prueba 3: un segundo request con la misma clave
de idempotencia pero diferente cuerpo retorna un pago **nuevo** en lugar del
original.

### Análisis

1. **Health checks verdes:** ambos servicios (payments-api, audit-api) están UP.
   Los contenedores están corriendo. La infraestructura es técnicamente correcta.

2. **El smoke test técnico pasó:** `smoke-v2.sh` (que incluye `smoke.sh`) envía
   el **mismo cuerpo** dos veces con la misma clave. Como el monto es idéntico
   en ambos requests, la lookup key (`idempotencyKey + amount`) es la misma,
   encuentra el pago existente y lo retorna. El `cmp` pasa. El smoke test
   **no detecta** el problema porque no varía el cuerpo entre requests.

3. **La prueba de negocio detectó el problema:** al enviar un cuerpo
   diferente (monto $999.99 en lugar de $500.00), la lookup key cambia
   (`"K999.99"` en lugar de `"K500.00"`), no encuentra el pago existente,
   y crea uno nuevo. Esto resulta en:
   - Dos IDs de pago diferentes
   - El monto del segundo pago es $999.99 (el valor hackeado)
   - Dos filas en la tabla `payments` con la misma clave de idempotencia
   - Dos eventos en el outbox y dos eventos de auditoría

### Causa raíz

El método `PaymentService.create()` usa `idempotencyKey + request.amount()`
como clave de deduplicación en lugar de solo `idempotencyKey`. Esto significa
que un reintento con un cuerpo diferente (monto diferente) no encuentra el
pago original y crea uno nuevo, rompiendo la promesa de idempotencia.

```
CAUSA RAÍZ:
  1. findByIdempotencyKey(idempotencyKey + request.amount()) →
     la lookup key depende del body, no solo del header
  2. persist() también guarda idempotencyKey + request.amount() →
     el stored key no coincide con el header original
  3. Resultado: mismo header + body diferente → nuevo pago → DUPLICATE PAYMENT
```

**El bug es sutil porque el smoke test no lo detecta:** el smoke test envía
el mismo cuerpo dos veces, por lo que la lookup key es la misma y el pago
existente se encuentra. Solo el business test, que envía un cuerpo diferente,
expone el problema.

---

## 10. Corrección

### Cambios aplicados

**1. Restaurar la lookup key en `PaymentService.create()`:**

```diff
  @Transactional
  public Payment create(String idempotencyKey, PaymentController.PaymentRequest request) {
-     return payments.findByIdempotencyKey(idempotencyKey + request.amount())
-         .orElseGet(() -> persist(idempotencyKey, request));
+     return payments.findByIdempotencyKey(idempotencyKey)
+         .orElseGet(() -> persist(idempotencyKey, request));
  }
```

**2. Restaurar la stored key en `PaymentService.persist()`:**

```diff
  private Payment persist(String idempotencyKey, PaymentController.PaymentRequest request) {
      ...
-     Payment payment = new Payment(UUID.randomUUID().toString(),
-         idempotencyKey + request.amount(), ...);
+     Payment payment = new Payment(UUID.randomUUID().toString(),
+         idempotencyKey, ...);
  }
```

### Por qué la corrección funciona

La idempotencia debe depender **únicamente del header `X-Idempotency-Key`**,
no del body. Un reintento puede legítimamente tener un body diferente (por
ejemplo, un cliente que presiona "pagar" dos veces con cantidades diferentes
por error). El sistema debe retornar el pago original y **ignorar el nuevo
body**. Al restaurar la lookup key a solo `idempotencyKey`, el sistema
encuentra el pago existente sin importar el body del segundo request.

La restricción `UNIQUE` en `idempotency_key` (que no fue modificada en este
escenario) sigue protegiendo contra duplicados a nivel de base de datos.

---

## 11. Recuperación — Ejecución final 🟢

Después de aplicar la corrección, se crea un nuevo commit y se empuja al
mismo PR. El pipeline se ejecuta nuevamente:

```
┌─────────────────────────────────────────────────────────────────┐
│  PR #43: "Improve idempotency: include body in dedup key"        │
│  Commit 2: "Revert: restore key-only dedup"                     │
│  Branch: feature/idempotency-body-match → main                   │
└─────────────────────────────────────────────────────────────────┘

Job 1: Architecture contract          ✅
Job 2: Build & technical smoke tests  ✅
Job 3: 🔒 Release Gate — Business Test ✅

  🟢 BUSINESS TEST: PASSED
  ╔═══════════════════════════════════════════════════╗
  ║  🟢 RELEASE GATE: PASSED                         ║
  ║  'Process a payment only once' — idempotency     ║
  ║   preserved                                      ║
  ║  This PR CAN be merged to main.                   ║
  ╚═══════════════════════════════════════════════════╝
```

**Resultado:** Pipeline verde. PR aprobado para merge.

---

## 12. Cómo reproducir desde un Codespace limpio

### Prerrequisitos

1. Abrir el repositorio en GitHub Codespaces
2. Esperar a que el dev container termine de construir

### Paso 1: Levantar el stack

```bash
cp .env.example .env
docker compose up --build -d --wait
docker compose ps
```

### Paso 2: Ejecutar la prueba de negocio (debe pasar)

```bash
bash scripts/business-test.sh
# Expected: 🟢 BUSINESS TEST: PASSED
```

### Paso 3: Aplicar el falso verde (introducir bug sutil)

```bash
bash scripts/falso-verde.sh apply
# Output: PaymentService.create() — lookup now uses key+amount instead of key only
#         PaymentService.persist() — stored key now includes amount
```

### Paso 4: Reconstruir el stack con el código bug

```bash
docker compose down -v
docker compose up --build -d --wait
```

### Paso 5: Verificar que el smoke test pasa (falso verde técnico)

```bash
bash scripts/smoke-v2.sh
# Expected: ✅ all 6 domains pass  ← TÉCNICO VERDE (smoke test no detecta el bug)
```

### Paso 6: Ejecutar la prueba de negocio (debe fallar)

```bash
bash scripts/business-test.sh
# Expected: 🔴 BUSINESS TEST: BLOCKED
#   ❌ DIFFERENT payment ID returned — DUPLICATE PAYMENT CREATED!
#   ❌ Found 2 payments (expected 1) — DUPLICATE ROWS DETECTED
```

### Paso 7: Verificar que la tecnología sigue verde

```bash
curl -s http://localhost:8080/health/payments | grep '"status":"UP"'
curl -s http://localhost:8080/health/audit | grep '"status":"UP"'
# Expected: Both return "status":"UP"
# → FALSO VERDE confirmado: tecnología verde, negocio rojo
```

### Paso 8: Revertir el falso verde (corregir)

```bash
bash scripts/falso-verde.sh revert
# Output: PaymentService.create() — lookup restored to key only
#         PaymentService.persist() — stored key restored to key only
```

### Paso 9: Reconstruir y verificar recuperación

```bash
docker compose down -v
docker compose up --build -d --wait
bash scripts/business-test.sh
# Expected: 🟢 BUSINESS TEST: PASSED
```

### Paso 10: Simulación local del Release Gate

```bash
# El workflow completo también se puede simular con:
make release-gate-demo
```

---

## Archivos clave del deber

| Archivo | Propósito |
|---------|-----------|
| `scripts/business-test.sh` | Prueba de negocio que verifica idempotencia con cuerpo diferente |
| `scripts/falso-verde.sh` | Script para aplicar/revertir el bug sutil (key+amount) |
| `.github/workflows/ci.yml` | Pipeline con 3 jobs: architecture, technical, **release-gate** |
| `docs/deber-01.md` | Este documento |
| `services/payments-api/.../PaymentService.java` | Lógica de idempotencia (lookup key a proteger) |
| `services/payments-api/.../Payment.java` | Restricción UNIQUE en `idempotency_key` (garantía a nivel DB) |

---

## Reflexión

> La disponibilidad técnica de un sistema (CPU, contenedores, base de datos,
> códigos HTTP 200) no garantiza que este esté cumpliendo la promesa de negocio
> para la cual fue construido.
>
> Un smoke test que solo verifica `GET /health → 200 OK` puede reportar todo
> en verde mientras ocurre una pérdida de negocio real. El Release Gate
> implementado en este deber desplaza la pregunta de:
>
> **"¿Está el sistema disponible?"**
>
> a:
>
> **"¿Está el sistema protegiendo el valor que prometió al negocio?"**
