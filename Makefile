# dfvm — install/uninstall the CLI onto $PATH.

PREFIX ?= $(HOME)/.local
BINDIR  = $(PREFIX)/bin
SELF   := $(abspath bin/dfvm)

.PHONY: install uninstall lint test help

help:
	@echo "make install    symlink bin/dfvm into $(BINDIR)"
	@echo "make uninstall  remove the symlink"
	@echo "make lint       shellcheck bin/ and lib/ (if shellcheck installed)"
	@echo "make test       run the regression tests (no VM is booted)"

install:
	@mkdir -p "$(BINDIR)"
	@ln -sf "$(SELF)" "$(BINDIR)/dfvm"
	@echo "linked $(BINDIR)/dfvm -> $(SELF)"
	@command -v dfvm >/dev/null 2>&1 || \
		echo "note: $(BINDIR) is not on your PATH — add it to use 'dfvm' directly."

uninstall:
	@rm -f "$(BINDIR)/dfvm"
	@echo "removed $(BINDIR)/dfvm"

lint:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck bin/dfvm lib/*.sh lib/installer/*.sh; \
	else \
		echo "shellcheck not installed — skipping"; \
	fi

test:
	@bash tests/run.sh
