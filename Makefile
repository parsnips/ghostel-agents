EMACS ?= emacs

# Where ghostel and its dependency compat live.  The defaults are where
# straight.el builds them; override for another package manager:
#   make test GHOSTEL_DIR=~/src/ghostel/lisp COMPAT_DIR=~/src/compat
GHOSTEL_DIR ?= $(HOME)/.emacs.d/straight/build/ghostel
COMPAT_DIR  ?= $(HOME)/.emacs.d/straight/build/compat

BATCH = $(EMACS) -Q --batch -L $(GHOSTEL_DIR) -L $(COMPAT_DIR) -L .

.PHONY: all compile lint test test-quick clean

all: compile test

# Warnings are errors, so the package stays clean for its users.
compile: clean
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile ghostel-agents.el

# The verb check takes any verb in a first line for a third-person
# opening, "Return what the dashboard shows", so it stays off.
lint:
	$(BATCH) --eval '(setq checkdoc-verb-check-experimental-flag nil)' \
	  --eval '(checkdoc-file "ghostel-agents.el")'

# Everything, including the tests that start real terminals and a
# throwaway Emacs daemon.  They skip themselves without ghostel's
# native module.
test:
	$(BATCH) -L test -l ghostel-agents-test -f ert-run-tests-batch-and-exit

# Only the tests that start no terminal.
test-quick:
	$(BATCH) -L test -l ghostel-agents-test \
	  --eval '(ert-run-tests-batch-and-exit (quote (not (tag native))))'

clean:
	rm -f *.elc test/*.elc
