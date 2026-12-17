# dousub developer tasks. On macOS use the docker-* targets (Bash 5 + flock needed).
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

VERSION   := $(shell cat VERSION)
DIST_NAME := dousub-$(VERSION)
DIST_DIR  := dist
IMAGE     ?= dousub-test

# Executable scripts are linted with -x so sourced libs resolve constants.
SCRIPTS := $(wildcard bin/dousub install.sh tests/mocks/* tests/stubs/* tests/e2e/*.sh docker/*.sh)
# Libraries are linted standalone; cross-module globals (E_*, S_*, DOUSUB_ROOT)
# are defined in lib/common.sh and bin/dousub, hence SC2034/SC2154 are excluded.
LIBS    := $(wildcard lib/*.sh tests/*.bash tests/unit/*.bash)
# Paths shipped in the release tarball.
DIST_PATHS := $(wildcard VERSION LICENSE README.md install.sh bin lib assets hermes docs)

.PHONY: help lint test e2e-mock check dist clean docker-image docker-test docker-e2e-mock e2e

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

lint: ## ShellCheck and bash -n on every script and library
	@for f in $(SCRIPTS) $(LIBS); do bash -n "$$f"; done
	shellcheck -x $(SCRIPTS)
	shellcheck -e SC2034,SC2154 $(LIBS)
	@for f in $(wildcard assets/*.json assets/schema/*.json tests/fixtures/*/*.json); do jq empty "$$f"; done
	@echo "lint: ok"

test: ## Run bats unit tests
	bats --print-output-on-failure tests/unit

e2e-mock: ## End-to-end pipeline with mock whisper (no network, no model)
	@if [[ -x tests/e2e/pipeline.sh ]]; then tests/e2e/pipeline.sh; else echo "e2e-mock: tests/e2e/pipeline.sh not present yet"; fi

check: lint test e2e-mock ## Everything CI runs except dist

dist: ## Build dist/dousub-<version>.tar.gz and its .sha256
	@mkdir -p $(DIST_DIR)
	@rm -rf "$(DIST_DIR)/$(DIST_NAME)" "$(DIST_DIR)/$(DIST_NAME).tar.gz"
	@mkdir -p "$(DIST_DIR)/$(DIST_NAME)"
	@cp -R $(DIST_PATHS) "$(DIST_DIR)/$(DIST_NAME)/"
	@COPYFILE_DISABLE=1 tar --no-xattrs -C $(DIST_DIR) -czf "$(DIST_DIR)/$(DIST_NAME).tar.gz" "$(DIST_NAME)"
	@rm -rf "$(DIST_DIR)/$(DIST_NAME)"
	@cd $(DIST_DIR) && { command -v sha256sum >/dev/null && sha256sum "$(DIST_NAME).tar.gz" || shasum -a 256 "$(DIST_NAME).tar.gz"; } > "$(DIST_NAME).tar.gz.sha256"
	@echo "dist: $(DIST_DIR)/$(DIST_NAME).tar.gz"
	@cat "$(DIST_DIR)/$(DIST_NAME).tar.gz.sha256"

clean: ## Remove build output
	rm -rf $(DIST_DIR)

docker-image: ## Build the debian:trixie test image
	docker build -q -t $(IMAGE) -f docker/Dockerfile.test docker >/dev/null

docker-test: docker-image ## lint + unit tests inside debian:trixie
	docker run --rm -v "$(CURDIR)":/home/tester/dousub:ro $(IMAGE) make lint test

docker-e2e-mock: docker-image ## Mock end-to-end pipeline inside debian:trixie
	docker run --rm -v "$(CURDIR)":/home/tester/dousub:ro $(IMAGE) make e2e-mock

e2e: docker-image ## Real install + real model end-to-end inside debian:trixie (slow)
	docker/run-e2e.sh
