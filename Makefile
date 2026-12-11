.DEFAULT_GOAL := help
SHELL := /bin/bash

HAS_FRONTEND := $(wildcard frontend/package.json)
TEST_DATABASE_URL ?= postgresql+psycopg://iris:iris@localhost:5432/iris_test

KIND_CLUSTER ?= iris
KUBECTL := kubectl --context kind-$(KIND_CLUSTER)
K8S_NS := iris
INGRESS_NGINX_VERSION := controller-v1.15.1
METRICS_SERVER_VERSION := v0.9.1

# API checks shared by `smoke` (Compose) and `k8s-smoke` (kind Ingress); $(1) = API base URL.
define smoke_api
	curl -fsS --retry 10 --retry-delay 2 --retry-all-errors $(1)/health
	curl -fsS --retry 10 --retry-delay 2 --retry-all-errors "$(1)/iris/setosa?page=1" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["total"]==50 and len(d["items"])==10, d'
endef

.PHONY: help setup format lint typecheck test test-integration check up down logs smoke clean \
	k8s-cluster k8s-build k8s-load k8s-deploy k8s-up k8s-down k8s-destroy k8s-smoke

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

setup: ## Install Python + frontend deps and git hooks
	uv sync --all-packages
	uv run pre-commit install
ifneq ($(HAS_FRONTEND),)
	npm --prefix frontend ci
endif

format: ## Auto-format and auto-fix
	uv run ruff format .
	uv run ruff check --fix .
ifneq ($(HAS_FRONTEND),)
	npm --prefix frontend run format
	npm --prefix frontend run lint -- --fix
endif

lint: ## Lint without changing files
	uv run ruff check .
	uv run ruff format --check .
ifneq ($(HAS_FRONTEND),)
	npm --prefix frontend run lint
	npm --prefix frontend run format:check
endif

typecheck: ## Static type checks
	uv run mypy
ifneq ($(HAS_FRONTEND),)
	npm --prefix frontend run type-check
endif

test: ## Unit tests (no database needed)
	uv run pytest -m "not integration"
ifneq ($(HAS_FRONTEND),)
	npm --prefix frontend run test:unit
endif

test-integration: ## Integration tests against the db container
	docker compose up -d --wait db
	TEST_DATABASE_URL=$(TEST_DATABASE_URL) uv run pytest -m integration --cov-fail-under=0

check: lint typecheck test ## Everything that must pass before a commit

up: ## Build and start the whole stack
	docker compose up -d --build --wait

down: ## Stop the stack (keeps the volume)
	docker compose down

logs: ## Follow logs
	docker compose logs -f

smoke: ## End-to-end check against the running stack
	$(call smoke_api,http://localhost:5000)
	curl -fsS http://localhost:8080/ > /dev/null
	curl -fsS "http://localhost:8080/api/iris/virginica/150" > /dev/null
	@echo "smoke OK"

k8s-cluster: ## kind cluster (created only if missing) + ingress-nginx + metrics-server
	@if kind get clusters | grep -qx '$(KIND_CLUSTER)'; then \
		echo "kind cluster '$(KIND_CLUSTER)' already exists"; \
	else \
		kind create cluster --name $(KIND_CLUSTER) --config k8s/kind-config.yaml; \
	fi
	$(KUBECTL) apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/$(INGRESS_NGINX_VERSION)/deploy/static/provider/kind/deploy.yaml
	$(KUBECTL) apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/$(METRICS_SERVER_VERSION)/components.yaml
	@# The patch appends to a list, so only add the flag (needed on kind) when it is missing.
	@$(KUBECTL) -n kube-system get deployment metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' \
		| grep -q -- --kubelet-insecure-tls || \
		$(KUBECTL) -n kube-system patch deployment metrics-server --type=json \
			-p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
	$(KUBECTL) -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=300s
	@# The admission webhook rejects Ingresses until its patch Job (deleted when done) has set the CA bundle.
	@for i in $$(seq 60); do \
		[ -n "$$($(KUBECTL) get validatingwebhookconfiguration ingress-nginx-admission -o jsonpath='{.webhooks[0].clientConfig.caBundle}')" ] \
			&& { echo "ingress-nginx admission webhook ready"; exit 0; }; \
		sleep 2; \
	done; \
	echo "timed out waiting for the ingress-nginx admission webhook" >&2; exit 1
	$(KUBECTL) -n kube-system rollout status deployment/metrics-server --timeout=300s

k8s-build: ## Build the seeder and API images (tag dev)
	docker build -f seeder/Dockerfile -t iris-seeder:dev .
	docker build -f api/Dockerfile -t iris-api:dev .

k8s-load: ## Load the dev images into the kind cluster
	kind load docker-image --name $(KIND_CLUSTER) iris-seeder:dev iris-api:dev

k8s-deploy: ## Apply the dev overlay and wait for the seeder and the API
	@test -f k8s/overlays/dev/secrets.env || \
		{ echo "k8s/overlays/dev/secrets.env missing: cp k8s/overlays/dev/secrets.env.example k8s/overlays/dev/secrets.env" >&2; exit 1; }
	$(KUBECTL) -n $(K8S_NS) delete job seeder --ignore-not-found
	$(KUBECTL) apply -k k8s/overlays/dev
	@# kubectl wait can't stop on "Complete or Failed", so poll (up to 300 s) and show the logs on failure.
	@for i in $$(seq 150); do \
		state=$$($(KUBECTL) -n $(K8S_NS) get job seeder -o jsonpath='{.status.conditions[?(@.status=="True")].type}'); \
		case "$$state" in \
			*Complete*) echo "seeder Job complete"; exit 0 ;; \
			*Failed*) echo "seeder Job failed:" >&2; $(KUBECTL) -n $(K8S_NS) logs job/seeder --all-containers >&2; exit 1 ;; \
		esac; \
		sleep 2; \
	done; \
	echo "timed out waiting for the seeder Job" >&2; exit 1
	@# Same `dev` tag on every build, so restart to load the new image; rollout status waits for the new pods.
	$(KUBECTL) -n $(K8S_NS) rollout restart deployment/api
	$(KUBECTL) -n $(K8S_NS) rollout status deployment/api --timeout=300s

k8s-up: k8s-cluster k8s-build k8s-load k8s-deploy ## Everything above, in order (like `make up`)

k8s-down: ## Delete the iris namespace (keeps the cluster)
	$(KUBECTL) delete namespace $(K8S_NS) --ignore-not-found

k8s-destroy: ## Delete the kind cluster
	kind delete cluster --name $(KIND_CLUSTER)

k8s-smoke: ## API checks through the kind Ingress
	$(call smoke_api,http://localhost/api)
	@echo "smoke OK"

clean: ## Remove caches
	rm -rf .pytest_cache .mypy_cache .ruff_cache .coverage htmlcov
