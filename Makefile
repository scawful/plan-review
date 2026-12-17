EMACS ?= emacs
# Optional: directory holding evil, for the Evil key test.
EVIL_DIR ?= $(firstword $(wildcard $(HOME)/.emacs.d/elpa/evil-*))

LOAD = -L . $(if $(EVIL_DIR),-L $(EVIL_DIR))

.PHONY: test compile clean

test:
	$(EMACS) -Q --batch $(LOAD) -l plan-review-test.el -f ert-run-tests-batch-and-exit

compile:
	$(EMACS) -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile plan-review.el
	rm -f plan-review.elc

clean:
	rm -f *.elc
