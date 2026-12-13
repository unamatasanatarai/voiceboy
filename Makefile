.DEFAULT_GOAL := help
.PHONY: help build run kill test check coverage crap crap-baseline mutation hotspots size size-baseline memsoak dmg release revoke clean

APP_NAME  ?= $(shell bash -c 'source ./scripts/config.sh && echo "$$APP_NAME"')
BUNDLE_ID ?= $(shell bash -c 'source ./scripts/config.sh && echo "$$BUNDLE_ID"')
APP_BUNDLE := build/$(APP_NAME).app

## help: Display this help message
help:
	@echo "Usage: make [target] [VERSION=x.y.z]"
	@echo ""
	@echo "Targets:"
	@awk '/^##/ { printf "  \033[36m%-20s\033[0m %s\n", substr($$2, 1, length($$2)-1), substr($$0, index($$0, $$3)) }' $(MAKEFILE_LIST)

## build: Compile application bundle (.app)
build:
	@./scripts/build.sh

## run: Kill running app, rebuild, and launch application
run: kill build
	@echo "==> Launching $(APP_NAME).app..."
	@open "$(APP_BUNDLE)"

## kill: Terminate running application instances
kill:
	@echo "==> Terminating running $(APP_NAME) instances..."
	@pkill -x "$(APP_NAME)" 2>/dev/null || true
	@sleep 0.2

## test: Run native Swift unit test suite
test:
	@./scripts/test.sh

## check: Quality gates for a finished task (size, crap, mutation vs master; memsoak if audio code changed)
check:
	@./scripts/check.sh $(if $(BASE),--base $(BASE))

## coverage: Run the Swift tests with code coverage (report in build/coverage/)
coverage:
	@./scripts/coverage.sh

## crap: CRAP risk scores; fails on functions over the threshold that are new or worse than the baseline
crap:
	@python3 tools/crap/test_crap.py
	@./tools/crap/run.sh --recompute

## crap-baseline: Accept the current CRAP scores as the new baseline (tools/crap/baseline.*)
crap-baseline:
	@./tools/crap/run.sh --recompute --baseline

## mutation: Mutation-test the Swift lines changed vs master (MUTATION_ARGS="--files X.swift" / "--all")
mutation:
	@python3 tools/mutation/test_mutate.py
	@[ -f build/coverage/export.json ] || ./scripts/coverage.sh
	@python3 tools/mutation/mutate.py $(MUTATION_ARGS)

## hotspots: Rank files and functions by churn x complexity (report only, never fails)
hotspots:
	@python3 tools/hotspots/test_hotspots.py
	@python3 tools/hotspots/hotspots.py $(HOTSPOTS_ARGS)

## size: File/type/function size and LCOM4 cohesion; fails on items over a limit that are new or worse
size:
	@python3 tools/size/test_size.py
	@python3 tools/size/size.py

## size-baseline: Accept the current sizes as the new baseline (tools/size/baseline.json)
size-baseline:
	@python3 tools/size/size.py --baseline

## memsoak: Run N dictations through the real transcriber; fails if memory keeps growing (MEMSOAK_ARGS=...)
memsoak:
	@./tools/memsoak/run.sh $(MEMSOAK_ARGS)

## dmg: Build styled DMG distribution package
dmg:
	@./scripts/build_dmg.sh

# Capture positional arguments for release targets (e.g. make release 1.1.0)
ifeq ($(firstword $(MAKECMDGOALS)),release)
  RELEASE_TARGET_VERSION := $(word 2,$(MAKECMDGOALS))
  ifneq ($(RELEASE_TARGET_VERSION),)
    $(eval $(RELEASE_TARGET_VERSION):;@:)
  endif
endif

## release: Release version (make release <version>), build DMG, tag & publish
release:
	@./scripts/release.sh $(if $(VERSION),$(VERSION),$(RELEASE_TARGET_VERSION))

## revoke: Reset permissions and clear macOS caches
revoke:
	@echo "==> Revoking macOS permissions for $(BUNDLE_ID) and resetting caches..."
	@tccutil reset All "$(BUNDLE_ID)" 2>/dev/null || true
	@touch "$(APP_BUNDLE)" 2>/dev/null || true
	@/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "$(APP_BUNDLE)" 2>/dev/null || true
	@qlmanage -r 2>/dev/null || true
	@qlmanage -r cache 2>/dev/null || true
	@killall Dock 2>/dev/null || true
	@echo "✅ Revoke and cache reset complete."

## clean: Remove build artifacts and temporary files
clean:
	@echo "==> Cleaning build artifacts..."
	@rm -rf build .build /tmp/RunSwiftTests* /tmp/VoiceBoy*
	@echo "✅ Clean complete."
