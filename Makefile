.PHONY: help deps compile test test.unit test.integration test.watch \
       run run.iex run.tui clean clean.all fmt fmt.check lint dialyzer \
       release release.tar docs

# ── Config ──────────────────────────────────────────────────────────

APP_NAME    := elx_agent
VERSION     := $(shell grep 'version:' mix.exs | head -1 | sed 's/.*"\(.*\)".*/\1/')
MIX_ENV     ?= dev
RELEASE_DIR := _build/prod/rel/$(APP_NAME)

# ── Help ────────────────────────────────────────────────────────────

help: ## Show this help
	@grep -E '^[a-zA-Z_.-]+:.*##' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

# ── Setup ───────────────────────────────────────────────────────────

deps: ## Fetch and compile dependencies
	mix deps.get
	mix deps.compile

compile: ## Compile the project
	mix compile --warnings-as-errors

# ── Test ────────────────────────────────────────────────────────────

test: ## Run all unit tests (excludes integration)
	mix test --exclude integration --trace

test.unit: ## Run unit tests only
	mix test --exclude integration --trace

test.integration: ## Run integration tests (requires MLX/GPU)
	mix test --only integration --trace

test.watch: ## Run tests on file change (requires fswatch)
	@command -v fswatch >/dev/null 2>&1 || { echo "Install fswatch: brew install fswatch"; exit 1; }
	@echo "Watching for changes..."
	fswatch -o apps/ config/ | xargs -n1 -I{} mix test --exclude integration --trace

test.guardrails: ## Run guardrails app tests only
	mix test apps/guardrails --trace

test.agent: ## Run elx_agent app tests only (excludes integration)
	mix test apps/elx_agent --exclude integration --trace

# ── Run ─────────────────────────────────────────────────────────────

run: ## Start the application
	mix run --no-halt

run.iex: ## Start with interactive shell
	iex -S mix

run.tui: ## Start the terminal user interface
	mix tui

# ── Code Quality ────────────────────────────────────────────────────

fmt: ## Format all Elixir files
	mix format

fmt.check: ## Check formatting without changes
	mix format --check-formatted

lint: compile ## Compile with warnings-as-errors
	mix compile --warnings-as-errors --force

dialyzer: ## Run Dialyzer static analysis (first run builds PLT)
	mix dialyzer

# ── Build & Package ─────────────────────────────────────────────────

release: ## Build a production release
	MIX_ENV=prod mix deps.get --only prod
	MIX_ENV=prod mix compile
	MIX_ENV=prod mix release $(APP_NAME)
	@echo "\nRelease built: $(RELEASE_DIR)"
	@echo "Start with:    $(RELEASE_DIR)/bin/$(APP_NAME) start"

release.tar: release ## Build release and create tarball
	@mkdir -p _build/pkg
	tar -czf _build/pkg/$(APP_NAME)-$(VERSION).tar.gz \
		-C _build/prod/rel $(APP_NAME)
	@echo "\nPackage: _build/pkg/$(APP_NAME)-$(VERSION).tar.gz"

# ── Docs ────────────────────────────────────────────────────────────

docs: ## Generate ExDoc documentation
	mix docs

# ── Clean ───────────────────────────────────────────────────────────

clean: ## Remove build artifacts
	mix clean

clean.all: ## Remove build artifacts, deps, and packages
	rm -rf _build deps
	rm -rf _build/pkg
	rm -rf apps/*/doc
