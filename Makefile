.PHONY: up down reset logs status smoke smoke-v2 biz-test falso-verde obs-up obs-down obs-status all-up all-down chaos-mongo recover-mongo release-gate-demo

up:
	docker compose up --build -d --wait

down:
	docker compose down

reset:
	docker compose -f observability/compose.yaml down -v || true
	docker compose down -v

logs:
	docker compose logs -f --tail=150

status:
	docker compose ps

smoke:
	bash scripts/smoke.sh

smoke-v2:
	bash scripts/smoke-v2.sh

biz-test:
	bash scripts/business-test.sh

falso-verde:
	@bash scripts/falso-verde.sh status
	@echo ""
	@echo "Usage: bash scripts/falso-verde.sh [apply|revert|status]"
	@echo "  apply  — introduce subtle bug (key+amount dedup)"
	@echo "  revert — restore correct idempotency (key only)"
	@echo "  status — check current state"

release-gate-demo: up
	@echo ""
	@echo "=== Running Release Gate Business Test ==="
	bash scripts/business-test.sh
	@echo ""
	@echo "=== Release Gate Demo Complete ==="

obs-up:
	docker compose -f observability/compose.yaml up -d

obs-down:
	docker compose -f observability/compose.yaml down

obs-status:
	docker compose -f observability/compose.yaml ps

all-up: up obs-up

all-down: obs-down down

chaos-mongo:
	docker compose stop mongo audit-api

recover-mongo:
	docker compose up -d --wait mongo audit-api
