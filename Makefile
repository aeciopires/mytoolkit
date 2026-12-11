SHELL          := /bin/bash

APP_NAME       := mytoolkit
# Single source of truth: the VERSION file ("make set-version NEW_VERSION=X.Y.Z" changes it).
# scripts/version.sh validates it (X.Y.Z): a missing or invalid file stops make.
VERSION        := $(shell scripts/version.sh get)
ifeq ($(strip $(VERSION)),)
$(error Invalid or missing VERSION file. See scripts/version.sh)
endif
IMAGE          := $(APP_NAME)
TAG            := $(VERSION)
PLATFORMS      := linux/amd64,linux/arm64
NAMESPACE      := $(APP_NAME)
KIND_CLUSTER   := kind-multinodes
KUBE_CONTEXT   := kind-$(KIND_CLUSTER)
SRC            := app
BIN_DIR        := bin
LDFLAGS        := -X github.com/aeciopires/mytoolkit/internal/version.Version=$(VERSION)
HOST_PORT      := 8080
CHART_DIR      := helm/$(APP_NAME)

REQUIRED_TOOLS := go git docker helm kubectl kind golangci-lint helm-docs

.DEFAULT_GOAL := help

##@ General

# Self-documented help. To show a new target in the help, add a comment
# starting with "##" on the line of the target ("target: ## Description").
# "##@ Name" starts a new section. Variables that can be overridden from the
# command line are documented with a "## Description" line just above the
# "VAR ?= value" line (a comment on the same line would add spaces to the
# value). Plain explanations use a single "#".
.PHONY: help
help: ## Show this help
	@awk 'BEGIN { FS = ":.*## " } \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5); next } \
		/^[a-zA-Z0-9_.-]+:.*## / { printf "  \033[36m%-21s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@awk '/^## / { desc = substr($$0, 4); next } \
		/^[A-Z_][A-Z0-9_]* *[?]=/ && desc != "" { n = split($$0, kv, / *[?]= */); def = (n > 1 && kv[2] != "") ? kv[2] : "empty"; \
			if (def ~ /[$$][(](shell|if) /) def = "computed, see the Makefile"; \
			if (!found++) printf "\n\033[1mVariables (override with make TARGET VAR=value)\033[0m\n"; \
			printf "  \033[36m%-21s\033[0m %s (default: %s)\n", kv[1], desc, def } \
		{ desc = "" }' $(MAKEFILE_LIST)
	@printf "\nUsage: make \033[36mTARGET\033[0m [VAR=value]\n"

##@ Version (single source of truth: the VERSION file)

.PHONY: version
version: ## Print the app version (VERSION file)
	@echo $(VERSION)

## New app version for set-version (X.Y.Z, without the "v" prefix)
NEW_VERSION ?=

.PHONY: set-version
set-version: ## Write NEW_VERSION in VERSION, the chart appVersion and the sample logs of the docs
	@test -n "$(NEW_VERSION)" || { echo "[ERROR] Usage: make set-version NEW_VERSION=X.Y.Z"; exit 1; }
	@scripts/version.sh set $(NEW_VERSION)

.PHONY: check-version
check-version: ## Check that the chart appVersion, image.tag, CHANGELOG.md and the docs match the VERSION file
	@scripts/version.sh check

##@ Build and run locally

.PHONY: build
build: ## Build the mytoolkit binary into bin/ (version from ./VERSION)
	mkdir -p $(BIN_DIR)
	cd $(SRC) && go build -ldflags="$(LDFLAGS)" -o ../$(BIN_DIR)/$(APP_NAME) ./cmd/mytoolkit

.PHONY: run
run: ## Run the web server locally (go run)
	cd $(SRC) && go run ./cmd/mytoolkit serve

.PHONY: mcp-run
mcp-run: ## Run the MCP server locally over stdio (go run)
	cd $(SRC) && go run ./cmd/mytoolkit mcp

.PHONY: mcp-run-http
mcp-run-http: ## Run the MCP server locally over streamable HTTP on :8081
	cd $(SRC) && go run ./cmd/mytoolkit mcp --transport http --port 8081

##@ Quality

.PHONY: test
test: ## Run unit tests
	cd $(SRC) && go test ./...

.PHONY: test-verbose
test-verbose: ## Run unit tests with verbose output
	cd $(SRC) && go test -v ./...

.PHONY: coverage
coverage: ## Run tests with coverage report
	cd $(SRC) && go test -coverprofile=coverage.out ./... && go tool cover -func=coverage.out

.PHONY: lint
lint: ## Run golangci-lint
	cd $(SRC) && golangci-lint run

.PHONY: fmt
fmt: ## Format Go source
	cd $(SRC) && gofmt -s -w .

.PHONY: vet
vet: ## Run go vet
	cd $(SRC) && go vet ./...

.PHONY: check-tools
check-tools: ## Verify required development/runtime tools are installed
	@missing=""; \
	for tool in $(REQUIRED_TOOLS); do \
		if command -v $$tool >/dev/null 2>&1; then \
			echo "[OK]      $$tool"; \
		else \
			echo "[MISSING] $$tool"; \
			missing="$$missing $$tool"; \
		fi; \
	done; \
	if command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then \
		echo "[MISSING] docker compose (plugin)"; \
		missing="$$missing docker-compose-plugin"; \
	fi; \
	if command -v helm >/dev/null 2>&1 && ! helm version --short 2>/dev/null | grep -q '^v4\.'; then \
		echo "[WRONG]   helm $$(helm version --short 2>/dev/null) - Helm 4 is required (Helm 3 is not supported)"; \
		missing="$$missing helm-v4"; \
	fi; \
	if [ -n "$$missing" ]; then \
		echo ""; echo "Missing tools:$$missing"; \
		exit 1; \
	fi; \
	echo ""; echo "All required tools are installed."

.PHONY: deps-check
deps-check: ## Verify the Go module graph is tidy (go.mod/go.sum hygiene)
	cd $(SRC) && go mod verify && go mod tidy -diff

##@ Docker and Compose

.PHONY: docker-build
docker-build: ## Build a local single-platform Docker image (version from ./VERSION)
	docker build --build-arg VERSION=$(VERSION) -t $(IMAGE):$(TAG) -t $(IMAGE):latest .

.PHONY: docker-buildx
docker-buildx: ## Build (and validate) a multi-arch image for linux/amd64 + linux/arm64
	docker buildx build --platform $(PLATFORMS) --build-arg VERSION=$(VERSION) -t $(IMAGE):$(TAG) .

.PHONY: docker-run
docker-run: ## Run the local Docker image on $(HOST_PORT)
	docker run --rm -p $(HOST_PORT):8080 $(IMAGE):$(TAG)

.PHONY: docker-push
docker-push: ## Prompt for Docker Hub credentials and push a multi-arch (amd64+arm64) image tagged $(VERSION)
	@read -p "Docker Hub username: " DOCKERHUB_USER; \
	read -s -p "Docker Hub password or access token: " DOCKERHUB_PASSWORD; echo; \
	read -p "Docker Hub repository (e.g. yourname/mytoolkit): " DOCKERHUB_REPO; \
	echo "$$DOCKERHUB_PASSWORD" | docker login --username "$$DOCKERHUB_USER" --password-stdin; \
	docker buildx build --platform $(PLATFORMS) --build-arg VERSION=$(VERSION) -t "$$DOCKERHUB_REPO:$(VERSION)" -t "$$DOCKERHUB_REPO:latest" --push .; \
	docker logout >/dev/null

.PHONY: compose-up
compose-up: ## Start the app + observability stack (Prometheus, Loki, Tempo, Jaeger, Alloy, Grafana) via docker compose
	VERSION=$(VERSION) docker compose up -d --build

.PHONY: compose-down
compose-down: ## Stop the docker compose stack (keeps the data volumes; add -v by hand to wipe them)
	docker compose --profile mcp down

##@ Helm chart

.PHONY: helm-check-version
helm-check-version: ## Fail unless the helm on PATH is Helm 4 (Helm 3 is not supported)
	@helm version --short 2>/dev/null | grep -q '^v4\.' || { \
		echo "Helm 4 is required, found: $$(helm version --short 2>/dev/null || echo none). See https://helm.sh/docs/intro/install/ or run 'mise install'." >&2; \
		exit 1; }

.PHONY: helm-lint
helm-lint: helm-check-version check-version ## Check the app version, then lint the Helm chart
	helm lint helm/$(APP_NAME)

.PHONY: helm-template
helm-template: helm-check-version ## Render the Helm chart locally
	helm template $(APP_NAME) helm/$(APP_NAME) --set ingress.enabled=true --set autoscaling.enabled=true

# The rendered image must be "<repository>:<VERSION>" (image.tag defaults to appVersion).
.PHONY: helm-check-image
helm-check-image: helm-check-version check-version ## Render the Helm chart and check that the image tag is the VERSION file's version
	@image="$$(helm template $(APP_NAME) $(CHART_DIR) | awk '$$1 == "image:" { gsub(/"/, "", $$2); print $$2; exit }')"; \
	if [ "$$image" != "$(IMAGE):$(VERSION)" ]; then \
	  echo "[ERROR] rendered image is '$$image', expected '$(IMAGE):$(VERSION)'"; exit 1; \
	fi; \
	echo "[OK] rendered image: $$image"

.PHONY: helm-set-appversion
helm-set-appversion: ## Sync $(CHART_DIR)/Chart.yaml's appVersion with the root VERSION file
	sed -i.bak -E 's/^appVersion: .*/appVersion: "$(VERSION)"/' $(CHART_DIR)/Chart.yaml
	rm -f $(CHART_DIR)/Chart.yaml.bak

.PHONY: helm-docs
helm-docs: helm-set-appversion ## Sync Chart.yaml's appVersion with VERSION, then regenerate helm/mytoolkit/README.md from README.md.gotmpl + values.yaml comments
	helm-docs --chart-search-root=helm

##@ API docs

.PHONY: swagger-gen
swagger-gen: ## Regenerate $(SRC)/docs (Swagger/OpenAPI spec) from @-annotations — run after touching any @Router/@Summary/etc. comment
	cd $(SRC) && go run github.com/swaggo/swag/cmd/swag@v1.16.6 init -g cmd/mytoolkit/main.go -o docs --parseDependency --parseInternal

##@ kind cluster

.PHONY: kind-load
kind-load: ## Load the local Docker image into the kind-multinodes cluster
	kind load docker-image $(IMAGE):$(TAG) --name $(KIND_CLUSTER)

.PHONY: helm-install
helm-install: helm-check-version ## helm upgrade --install against $(KUBE_CONTEXT) / namespace $(NAMESPACE)
	helm upgrade --install $(APP_NAME) helm/$(APP_NAME) \
		--namespace $(NAMESPACE) --create-namespace \
		--kube-context $(KUBE_CONTEXT)

.PHONY: helm-uninstall
helm-uninstall: helm-check-version ## helm uninstall from $(KUBE_CONTEXT) / namespace $(NAMESPACE)
	helm uninstall $(APP_NAME) --namespace $(NAMESPACE) --kube-context $(KUBE_CONTEXT)

.PHONY: helm-test
helm-test: helm-check-version ## Run helm test (hits /healthz) against the installed release
	helm test $(APP_NAME) --namespace $(NAMESPACE) --kube-context $(KUBE_CONTEXT)

##@ Cleanup

.PHONY: clean
clean: ## Remove build artifacts
	rm -rf $(BIN_DIR) $(SRC)/coverage.out
