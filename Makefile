# dfly-vm — install/uninstall the CLI onto $PATH.

PREFIX ?= $(HOME)/.local
BINDIR  = $(PREFIX)/bin
SELF   := $(abspath bin/dfly-vm)

.PHONY: install uninstall lint help

help:
	@echo "make install    symlink bin/dfly-vm into $(BINDIR)"
	@echo "make uninstall  remove the symlink"
	@echo "make lint       shellcheck bin/ and lib/ (if shellcheck installed)"

install:
	@mkdir -p "$(BINDIR)"
	@ln -sf "$(SELF)" "$(BINDIR)/dfly-vm"
	@echo "linked $(BINDIR)/dfly-vm -> $(SELF)"
	@command -v dfly-vm >/dev/null 2>&1 || \
		echo "note: $(BINDIR) is not on your PATH — add it to use 'dfly-vm' directly."

uninstall:
	@rm -f "$(BINDIR)/dfly-vm"
	@echo "removed $(BINDIR)/dfly-vm"

lint:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck bin/dfly-vm lib/*.sh lib/installer/*.sh; \
	else \
		echo "shellcheck not installed — skipping"; \
	fi
