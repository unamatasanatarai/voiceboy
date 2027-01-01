.DEFAULT_GOAL := help
.PHONY: help build run kill test coverage hotspots memsoak dmg revoke clean

APP_NAME  ?= $(shell bash -c 'source ./scripts/config.sh && echo "$$APP_NAME"')
BUNDLE_ID ?= $(shell bash -c 'source ./scripts/config.sh && echo "$$BUNDLE_ID"')
APP_BUNDLE := build/$(APP_NAME).app

## help: Display this help message
help:
	@echo "Usage: make [target]"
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

## coverage: Run the Swift tests with code coverage (report in build/coverage/)
coverage:
	@./scripts/coverage.sh

## hotspots: Rank files and functions by churn x complexity (report only, never fails)
hotspots:
	@python3 tools/hotspots/test_hotspots.py
	@python3 tools/hotspots/hotspots.py $(HOTSPOTS_ARGS)

## memsoak: Run N dictations through the real transcriber; fails if memory keeps growing (MEMSOAK_ARGS=...)
memsoak:
	@./tools/memsoak/run.sh $(MEMSOAK_ARGS)

## dmg: Build styled DMG distribution package
dmg:
	@./scripts/build_dmg.sh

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
