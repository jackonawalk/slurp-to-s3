# slurp-to-s3. Run `make help` for the list of commands.
# Restore targets take lowercase variables (path=, at=, to=, machine=) because
# PATH is reserved by make.

SHELL := /bin/bash
.DEFAULT_GOAL := help
S := ./scripts

restore_args = $(if $(at),--at "$(at)") $(if $(to),--to "$(to)") $(if $(machine),--machine "$(machine)")

.PHONY: help setup deploy credentials forget-credentials backup full-backup dry-run install uninstall \
        status logs restore versions ls lint menubar

help: ## Show this help
	@awk 'BEGIN{FS=":.*## "} /^[a-z-]+:.*## /{printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

setup: ## Guided first-time setup (recommended)
	@./setup.sh

deploy: ## Create/update the AWS stack (bucket, IAM user, budget)
	@$(S)/deploy.sh

credentials: ## Create or rotate the backup key (stored in Keychain)
	@$(S)/setup-credentials.sh

forget-credentials: ## Remove the backup key from Keychain (does not delete it in AWS)
	@source $(S)/lib.sh && load_config && keychain_delete access-key-id && keychain_delete secret-access-key && ok "Removed from Keychain"

backup: ## Back up now (quick run, or full sync when one is due)
	@$(S)/backup.sh

full-backup: ## Full sync now: also catches moved-in files
	@FULL=1 $(S)/backup.sh

dry-run: ## Preview what a backup would upload
	@DRYRUN=1 $(S)/backup.sh

install: ## Schedule automatic backups (launchd)
	@$(S)/install-agent.sh

uninstall: ## Stop automatic backups (keeps your data)
	@$(S)/uninstall-agent.sh

status: ## Show schedule, last run and recent log
	@$(S)/status.sh

logs: ## Follow today's backup log
	@tail -f "$$HOME/Library/Logs/slurp-to-s3/backup-$$(date +%Y-%m-%d).log"

restore: ## Restore: make restore path=Documents/x [at="2026-11-30 14:00"] [to=DIR] [machine=NAME]
	@test -n "$(path)" || { echo 'Usage: make restore path=Documents/x [at="YYYY-MM-DD HH:MM"] [to=DIR]'; exit 1; }
	@$(S)/restore.sh $(restore_args) "$(path)"

versions: ## List saved versions: make versions path=Documents/x.txt
	@test -n "$(path)" || { echo 'Usage: make versions path=Documents/file.txt'; exit 1; }
	@$(S)/restore.sh $(restore_args) --versions "$(path)"

ls: ## Browse the backup: make ls [path=Documents]
	@$(S)/restore.sh $(restore_args) --ls "$(path)"

menubar: ## Build and (re)start the menu bar item only
	@$(S)/install-menubar.sh

lint: ## Lint the template and scripts (needs cfn-lint + shellcheck, or uvx)
	@if command -v cfn-lint >/dev/null; then cfn-lint infra/template.yaml; \
	  elif command -v uvx >/dev/null; then uvx cfn-lint infra/template.yaml; \
	  else echo "cfn-lint not found (pip install cfn-lint)"; exit 1; fi
	@if command -v shellcheck >/dev/null; then shellcheck -x setup.sh scripts/*.sh; \
	  elif command -v uvx >/dev/null; then uvx --from shellcheck-py shellcheck -x setup.sh scripts/*.sh; \
	  else echo "shellcheck not found (brew install shellcheck)"; exit 1; fi
	@echo "Lint passed"
