# SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>
#
# SPDX-License-Identifier: MPL-2.0

THIS_MAKEFILE := $(lastword $(MAKEFILE_LIST))
SHELL = /bin/sh
.SUFFIXES:

# Local, unversioned overrides.
-include Makefile.local

# Tooling and installation locations. Override HOME/PREFIX for staged tests.
MIX             ?= mix
INSTALL         ?= install
INSTALL_PROGRAM ?= $(INSTALL) -m 0755
INSTALL_DATA    ?= $(INSTALL) -m 0644
SYSTEMCTL       ?= systemctl
LOGINCTL        ?= loginctl

PREFIX           ?= $(HOME)/.local
OPTDIR           ?= $(PREFIX)/opt/coding-agent
CURRENT          ?= $(OPTDIR)/current
BINDIR           ?= $(PREFIX)/bin
SYSTEMD_USER_DIR ?= $(HOME)/.config/systemd/user
UNIT_NAME        ?= coding-agent.service
UNIT_PATH        := $(SYSTEMD_USER_DIR)/$(UNIT_NAME)
WRAPPER          := $(BINDIR)/coding_agent

RELEASE_DIR := _build/prod/rel/coding_agent
UNIT_TEMPLATE := packaging/systemd/coding-agent.service

ifndef DEBUG
.SILENT:
endif

.PHONY: all compile deps build test check doc commit format format-check reuse
.PHONY: install uninstall ensure-release clean mostlyclean distclean maintainer-clean help

##
## BUILD
## -----

## all                 » default target: build the installable release
all: build

## deps                » fetch Hex dependencies
deps:
	$(MIX) deps.get

## compile             » compile the app in the dev environment with warnings as errors
compile: deps
	$(MIX) compile --warnings-as-errors

## build               » build the OTP release (prod, with ERTS; does not clean first)
build: deps
	MIX_ENV=prod $(MIX) compile --warnings-as-errors
	MIX_ENV=prod $(MIX) release --overwrite

## test                » run the test suite (LLM-free, network-free)
test: compile
	$(MIX) test

## check               » run the tests (GNU standard alias)
check: test

## doc                 » generate API documentation
doc:
	$(MAKE) -C docs build

##
## INSTALLATION
## ------------

## ensure-release      » build the release when it is missing or stale
ensure-release:
	@if [ ! -x "$(RELEASE_DIR)/bin/coding_agent" ] || \
	    [ -n "$$(find lib config priv rel mix.exs mix.lock -type f -newer "$(RELEASE_DIR)/bin/coding_agent" -print -quit 2>/dev/null)" ]; then \
		printf 'release missing or stale; running make build\n'; \
		$(MAKE) build; \
	fi

## install             » install the release, systemd user unit and client wrapper in $HOME
install: ensure-release
	@set -e; \
	service_available=0; \
	if command -v "$(SYSTEMCTL)" >/dev/null 2>&1 && \
	   "$(SYSTEMCTL)" --user show-environment >/dev/null 2>&1; then \
		service_available=1; \
		"$(SYSTEMCTL)" --user stop "$(UNIT_NAME)" >/dev/null 2>&1 || true; \
	fi; \
	mkdir -p "$(dir $(CURRENT))" "$(BINDIR)" "$(SYSTEMD_USER_DIR)"; \
	rm -rf "$(CURRENT).new" "$(CURRENT).old"; \
	cp -a "$(RELEASE_DIR)" "$(CURRENT).new"; \
	if [ -e "$(CURRENT)" ]; then mv "$(CURRENT)" "$(CURRENT).old"; fi; \
	if mv "$(CURRENT).new" "$(CURRENT)"; then \
		rm -rf "$(CURRENT).old"; \
	else \
		if [ -e "$(CURRENT).old" ]; then mv "$(CURRENT).old" "$(CURRENT)"; fi; \
		printf 'could not install release at %s\n' "$(CURRENT)" >&2; \
		exit 1; \
	fi; \
	sed -e 's|@CURRENT@|$(CURRENT)|g' -e 's|@BINDIR@|$(BINDIR)|g' \
		"$(UNIT_TEMPLATE)" > "$(UNIT_PATH).tmp"; \
	chmod 0644 "$(UNIT_PATH).tmp"; \
	mv "$(UNIT_PATH).tmp" "$(UNIT_PATH)"; \
	printf '%s\n' '#!/bin/sh' 'exec "$(CURRENT)/bin/coding_agent" start "$$@"' > "$(WRAPPER)"; \
	chmod 0755 "$(WRAPPER)"; \
	if [ "$$service_available" = 1 ]; then \
		"$(SYSTEMCTL)" --user daemon-reload; \
		"$(SYSTEMCTL)" --user enable "$(UNIT_NAME)"; \
		"$(SYSTEMCTL)" --user start "$(UNIT_NAME)"; \
		printf 'service %s enabled and started\n' "$(UNIT_NAME)"; \
	else \
		printf 'systemd user session not reachable; installed files only\n' >&2; \
		printf 'start later: systemctl --user daemon-reload && systemctl --user enable --now %s\n' "$(UNIT_NAME)" >&2; \
	fi; \
	printf 'note: enable lingering separately if the service should survive logout: loginctl enable-linger "$$USER"\n'

## uninstall           » stop/disable the service and remove everything install created
uninstall:
	@set -e; \
	if command -v "$(SYSTEMCTL)" >/dev/null 2>&1 && \
	   "$(SYSTEMCTL)" --user show-environment >/dev/null 2>&1; then \
		"$(SYSTEMCTL)" --user disable --now "$(UNIT_NAME)" >/dev/null 2>&1 || true; \
		rm -f "$(UNIT_PATH)" "$(UNIT_PATH).tmp"; \
		"$(SYSTEMCTL)" --user daemon-reload >/dev/null 2>&1 || true; \
	else \
		rm -f "$(UNIT_PATH)" "$(UNIT_PATH).tmp"; \
	fi; \
	rm -rf "$(OPTDIR)"; \
	rm -f "$(WRAPPER)"

##
## CLEANUP
## -------

## clean               » remove all build results (installed files are untouched)
clean: mostlyclean
	rm -rf cover docs/build doc
	rm -f erl_crash.dump

## mostlyclean         » remove compiled/release artifacts
mostlyclean:
	rm -rf _build

## distclean           » alias for clean
distclean: clean

## maintainer-clean    » remove build results and fetched dependencies
maintainer-clean: clean
	rm -rf deps

##
## CODE QUALITY
## ------------

## commit              » execute the pre-commit checks (format + warnings + tests)
commit:
	$(MIX) format --check-formatted
	MIX_ENV=test $(MIX) compile --warnings-as-errors
	$(MIX) test

## format              » format the sources
format:
	$(MIX) format

## format-check        » verify formatting without changing files
format-check:
	$(MIX) format --check-formatted

## reuse               » run reuse lint
reuse:
	reuse lint

##
## MISCELLANEOUS
## -------------

## help                » show this help message
help:
	@sed -n -e "s/^## \?\(.*\)/\1/p" "$(THIS_MAKEFILE)"
	@echo ""
	@echo "VARIABLE VALUE"
	@echo "--------------"
	@echo "PREFIX           = $(PREFIX)"
	@echo "OPTDIR           = $(OPTDIR)"
	@echo "CURRENT          = $(CURRENT)"
	@echo "BINDIR           = $(BINDIR)"
	@echo "SYSTEMD_USER_DIR = $(SYSTEMD_USER_DIR)"
	@echo "UNIT_NAME        = $(UNIT_NAME)"
	@echo "RELEASE_DIR      = $(RELEASE_DIR)"
