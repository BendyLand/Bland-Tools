# Top-level Makefile for bland-tools orchestrator, child subtools, and git management

PREFIX   ?= $(HOME)/.local
PLATFORM ?=
TOOLS    ?= blcap blconv bldiff blfmt blmake blmath
CODEC    ?= auto

BUILD_FLAGS := --codec "$(CODEC)" --tools "$(TOOLS)"
ifneq ($(PLATFORM),)
BUILD_FLAGS += --platform "$(PLATFORM)"
endif

.PHONY: all build orchestrator subtools clean install install-links uninstall \
        status pull update sync init-repos test \
        setup-cross release \
        cross-linux-x86_64 cross-linux-arm64 cross-macos-x86_64 cross-macos-arm64 \
        cross-windows-x86_64 cross-windows-arm64

all: build

build:
	./scripts/build.sh $(BUILD_FLAGS)

orchestrator:
	./scripts/build.sh $(BUILD_FLAGS) --orchestrator-only

# Cross-compilation & multi-platform GitHub Release packaging targets
setup-cross:
	./scripts/setup-cross.sh

release:
	./scripts/build-release.sh --tools "$(TOOLS)"

cross-linux-x86_64:
	./scripts/build.sh --platform linux-x86_64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

cross-linux-arm64:
	./scripts/build.sh --platform linux-arm64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

cross-macos-x86_64:
	./scripts/build.sh --platform macos-x86_64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

cross-macos-arm64:
	./scripts/build.sh --platform macos-arm64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

cross-windows-x86_64:
	./scripts/build.sh --platform windows-x86_64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

cross-windows-arm64:
	./scripts/build.sh --platform windows-arm64 --codec "$(CODEC)" --tools "$(TOOLS)" --package-tgz dist/releases

install: build
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 ./blandtools "$(DESTDIR)$(PREFIX)/bin/blandtools"
	@echo "Installed $(DESTDIR)$(PREFIX)/bin/blandtools"

install-links: install
	"$(DESTDIR)$(PREFIX)/bin/blandtools" --bland-links "$(DESTDIR)$(PREFIX)/bin"

uninstall:
	rm -f "$(DESTDIR)$(PREFIX)/bin/blandtools"

# Repository & submodule maintenance shortcuts
status:
	./scripts/repos.sh status

init-repos:
	./scripts/repos.sh init

pull update:
	./scripts/repos.sh pull

sync:
	./scripts/repos.sh sync

test: build
	./blandtools --bland-list
	./blandtools bldiff --help >/dev/null
	./blandtools blfmt --help >/dev/null
	./blandtools blconv --help >/dev/null
	./blandtools blcap --help >/dev/null
	./blandtools blmake --version >/dev/null
	./blandtools blmath help >/dev/null
	./blandtools math add 2 3 >/dev/null
	./blandtools fmt --help >/dev/null
	./blandtools diff --help >/dev/null
	@echo "All embedded subtool smoke checks passed!"

clean:
	rm -rf build dist blandtools blandtools.exe
