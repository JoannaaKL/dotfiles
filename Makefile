.PHONY: lint shellcheck secrets test doctor hooks install

lint: shellcheck secrets
	@echo "All checks passed."

shellcheck:
	@echo "Running shellcheck..."
	@git ls-files | while IFS= read -r file; do \
		if [ -f "$$file" ] && { case "$$file" in *.sh) true ;; *) head -1 "$$file" | grep -qE '^#!.*bash' ;; esac; }; then \
			printf '%s\n' "$$file"; \
		fi; \
	done | sort -u | xargs shellcheck -x --severity=style

secrets:
	@echo "Scanning tracked files for credentials and machine-specific paths..."
	@./scan-secrets.sh --tracked

test:
	@./tests/run.sh

doctor:
	@./doctor.sh

hooks:
	@git config --local core.hooksPath .githooks
	@echo "Git hooks enabled (.githooks)"

install:
	@./install.sh
