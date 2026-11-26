PACKER ?= packer
DIR    := packer

SHELL_SCRIPTS := $(wildcard $(DIR)/scripts/*.sh) $(wildcard $(DIR)/files/root/*.sh) \
                 $(DIR)/files/usr/local/lib/vmtools/common.sh

.PHONY: help init fmt validate build build-force lint test check

help:
	@echo "make init        Packer-Plugins installieren"
	@echo "make validate    Packer-Konfiguration prüfen (braucht $(DIR)/vcenter.auto.pkrvars.hcl)"
	@echo "make build       Template in vCenter bauen"
	@echo "make build-force wie build, vorhandenes Template gleichen Namens wird ersetzt"
	@echo "make lint        shellcheck + packer fmt -check"
	@echo "make test        Offline-Tests der VM-Scripts"
	@echo "make check       lint + test + validate"

init:
	$(PACKER) init $(DIR)

fmt:
	$(PACKER) fmt $(DIR)

validate: init
	$(PACKER) validate $(DIR)

build: init
	$(PACKER) build $(DIR)

build-force: init
	$(PACKER) build -force $(DIR)

lint:
	shellcheck -x -P SCRIPTDIR $(SHELL_SCRIPTS)
	shellcheck -s sh $(DIR)/files/tinycore/bootlocal.sh
	$(PACKER) fmt -check -diff $(DIR)

test:
	tests/run-tests.sh

check: lint test validate
