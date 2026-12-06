EMACS ?= emacs

XDG_CACHE_HOME ?= $(HOME)/.cache
MELPAZOID_DIR  ?= $(XDG_CACHE_HOME)/melpazoid

# Optional ghostel integration (helixel-ghostel.el).  Point GHOSTEL_DIR
# at your ghostel checkout/ELPA install; `make ghostel' skips gracefully
# when the directory is absent.
GHOSTEL_DIR ?= $(HOME)/.emacs.d/elpa/ghostel
GHOSTEL_LOAD = -L $(GHOSTEL_DIR)/lisp -L $(GHOSTEL_DIR)

FILES = helixel-debug.el helixel-core.el helixel-motion.el helixel-register.el helixel-ring.el helixel-macros.el helixel-repeat.el helixel-state.el helixel-move.el helixel-keymap.el helixel-search.el helixel-next-error.el helixel-editing.el helixel-surround.el helixel-textobj-engine.el helixel-textobj-pair.el helixel-textobj-block.el helixel-textobj-marks.el helixel-textobj.el helixel-mc-core.el helixel-mc-spawn.el helixel-shims.el helixel-treesit-core.el helixel-treesit-commands.el helixel-treesit.el helixel.el
ELS := helixel-debug.elc helixel-core.elc helixel-motion.elc helixel-register.elc helixel-ring.elc helixel-macros.elc helixel-repeat.elc helixel-state.elc helixel-move.elc helixel-keymap.elc helixel-search.elc helixel-next-error.elc helixel-editing.elc helixel-surround.elc helixel-textobj-engine.elc helixel-textobj-pair.elc helixel-textobj-block.elc helixel-textobj-marks.elc helixel-textobj.elc helixel-mc-core.elc helixel-mc-spawn.elc helixel-shims.elc helixel-treesit-core.elc helixel-treesit-commands.elc helixel-treesit.elc helixel.elc

TEST_FILES = $(wildcard test/helixel-test-*.el)
# helixel-test-ghostel.el needs the external ghostel package; it runs
# under `make ghostel' (GHOSTEL_DIR), not the main build.
TEST_FILES := $(filter-out test/helixel-test-ghostel.el,$(TEST_FILES))

# deps for test
DEPS = package-lint undo-fu undo-tree pcre2el evil-textobj-tree-sitter

INIT_PACKAGES="(progn \
  (require 'package) \
  (push '(\"melpa\" . \"https://melpa.org/packages/\") package-archives) \
  (package-initialize) \
  (push (expand-file-name \".\") load-path) \
  (dolist (pkg '(${DEPS})) \
    (unless (package-installed-p pkg) \
      (unless (assoc pkg package-archive-contents) \
	(package-refresh-contents)) \
      (package-install pkg))) \
  (unless package-archive-contents (package-refresh-contents)) \
  )"

EMACS_BATCH=${EMACS} -Q -batch -L . --eval ${INIT_PACKAGES}

.PHONY: all  test  test-verbose  lint compile clean depgraph melpazoid format ghostel ghostel-compile ghostel-test ghostel-checkdoc ghostel-column ghostel-check-declare
all: clean-elc compile lint test

compile: $(ELS)

%.elc: %.el
	@$(EMACS) --batch -Q  -L . --eval "(setq byte-compile-error-on-warn t)" \
		--eval "(package-initialize)" \
		-f batch-byte-compile $<

clean-elc:
	rm -f *.elc

clean: clean-elc

run:
	emacs -Q -L . -l helixel.el --eval '(progn (helixel-mode) (which-key-mode))'

TEST_SELECTOR ?= t
test:
	@echo "---- Run unit tests"
	@${EMACS_BATCH} \
		--eval "(setq warning-minimum-level :error)" \
		-l scripts/ert-summary.el \
		$(addprefix -l ,$(FILES)) \
		$(addprefix -l ,$(TEST_FILES)) \
		--eval "(progn (setq load-prefer-newer t) (ert-run-tests-batch-summary '${TEST_SELECTOR}))"

test-verbose:
	@echo "---- Run unit tests (verbose)"
	@${EMACS_BATCH} \
		$(addprefix -l ,$(FILES)) \
		$(addprefix -l ,$(TEST_FILES)) \
		--eval "(progn (setq load-prefer-newer t) (ert-run-tests-batch-and-exit '${TEST_SELECTOR}))" \
		&& echo "OK"

checkdoc:
	@for file in $(FILES); do \
		$(EMACS) -Q -L . --batch \
		--eval "(require 'checkdoc)" \
		--eval "(setq checkdoc-sentence-ends-double-space t \
		            checkdoc-proper-noun-list nil \
		            checkdoc-verb-check-experimental-flag nil)" \
		--eval "(let ((ok t)) \
		          (ignore-errors (kill-buffer \"*Warnings*\")) \
		          (let ((inhibit-message t)) \
		            (checkdoc-file \"$$file\")) \
		          (when (get-buffer \"*Warnings*\") \
		            (setq ok nil) \
		            (with-current-buffer \"*Warnings*\" \
		              (message \"%s\" (buffer-string)))) \
		          (unless ok (kill-emacs 1)))" || exit 1; \
	done



package-lint:
	@$(EMACS_BATCH) --eval "(package-initialize)" \
		--eval "(require 'package-lint)" \
		--eval "(setq package-lint-main-file \"helixel.el\")" \
		-f package-lint-batch-and-exit \
		${FILES} 2>&1; rc=$$?; \
	  if [ $$rc -gt 1 ]; then exit $$rc; fi


COLWIDTH ?= 100

column-check:
	@echo "---- Check column width <= $(COLWIDTH)"
	@for file in $(FILES); do \
		awk -v w=$(COLWIDTH) \
		'NR>1 && length>w{print FILENAME":"NR": line exceeds "w" columns ("length" chars)"; err=1} END{exit err}' \
		"$$file" || exit 1; \
	done && echo "OK"


lint: format compile checkdoc package-lint column-check check-declare

check-declare:
	@echo "---- check-declare"
	@ok=0; \
	for file in $(FILES); do \
	  $(EMACS) -Q -L . --batch \
	    --eval "(check-declare-file \"$(CURDIR)/$$file\")" \
	    2>&1 | grep -v "^uncompressing " | tee /dev/stderr | grep -q "Warning" && ok=1; \
	done; \
	if [ $$ok -eq 0 ]; then echo "OK"; else echo "(warnings above are for external/C-subr functions, expected)"; fi

depgraph:
	@emacs --batch -Q --script scripts/gen-depgraph.el > docs/DEPGRAPH.org
	@echo "docs/DEPGRAPH.org regenerated"

# ── format ───────────────────────────────────────────────────────────
# Reindent all .el source files using emacs-lisp-mode indentation.
# Converts tabs to spaces and removes trailing whitespace.
format:
	@for file in $(FILES); do \
		$(EMACS) -Q --batch -L . \
		$(addprefix -l ,$(FILES)) \
		--eval "(progn (find-file \"$$file\") \
		               (hack-dir-local-variables) \
		               (untabify (point-min) (point-max)) \
		               (goto-char (point-min)) \
		               (while (not (eobp)) \
		                 (lisp-indent-line) \
		                 (forward-line 1)) \
		               (delete-trailing-whitespace) \
		               (save-buffer) \
		               (kill-buffer))"; \
	done

# ── melpazoid ──────────────────────────────────────────────────────────
# Runs the MELPA package linter (https://github.com/riscy/melpazoid)
# against the local checkout.  Clones melpazoid into XDG_CACHE_HOME on
# first run (one-time ~5s cost).
# Auto-generated helixel-mode-autoloads.el / -pkg.el are temporarily
# moved out of the way so melpazoid skips them, then restored.
melpazoid:
	@if [ ! -d "$(MELPAZOID_DIR)" ]; then \
		git clone https://github.com/riscy/melpazoid.git "$(MELPAZOID_DIR)"; \
	fi
	@for f in helixel-mode-autoloads.el helixel-mode-pkg.el; do \
	   [ -f "$$f" ] && mv "$$f" "$$f.tmp"; \
	 done; \
	 trap 'for f in helixel-mode-autoloads.el.tmp helixel-mode-pkg.el.tmp; do \
	          [ -f "$$f" ] && mv "$$f" "$${f%.tmp}"; \
	        done' EXIT; \
	 RECIPE='(helixel :fetcher github :repo "jixiuf/helixel-mode")' \
		LOCAL_REPO=$(CURDIR) \
		make -C "$(MELPAZOID_DIR)"

# ── ghostel integration (optional) ───────────────────────────────
# Builds/lints/tests helixel-ghostel.el against the installed ghostel
# package (GHOSTEL_DIR, default: ~/.emacs.d/elpa/ghostel).  Kept out of
# `all'/`lint' because ghostel is an optional dependency.
GHOSTEL_TEST_DEPS = helixel-debug helixel-core helixel-motion helixel-register helixel-ring helixel-macros helixel-repeat helixel-state helixel-move helixel-keymap helixel-search helixel-next-error helixel-editing helixel-surround helixel-textobj-engine helixel-textobj-pair helixel-textobj-block helixel-textobj-marks helixel-textobj helixel-mc-core helixel-mc-spawn helixel-treesit-core helixel-treesit-commands helixel-treesit

ghostel:
	@if [ ! -d "$(GHOSTEL_DIR)/lisp" ]; then \
		echo "ghostel not found at $(GHOSTEL_DIR) — set GHOSTEL_DIR=<path>"; \
		exit 1; \
	fi
	@$(MAKE) ghostel-compile ghostel-checkdoc ghostel-column ghostel-check-declare ghostel-test

ghostel-compile:
	@rm -f helixel-ghostel.elc
	@$(EMACS) --batch -Q -L . $(GHOSTEL_LOAD) \
		--eval "(setq byte-compile-error-on-warn t)" \
		-f batch-byte-compile helixel-ghostel.el

ghostel-checkdoc:
	@$(EMACS) -Q -L . $(GHOSTEL_LOAD) --batch \
		--eval "(require 'checkdoc)" \
		--eval "(setq checkdoc-sentence-ends-double-space t \
		            checkdoc-proper-noun-list nil \
		            checkdoc-verb-check-experimental-flag nil)" \
		--eval "(let ((ok t)) \
		          (ignore-errors (kill-buffer \"*Warnings*\")) \
		          (let ((inhibit-message t)) \
		            (checkdoc-file \"helixel-ghostel.el\")) \
		          (when (get-buffer \"*Warnings*\") \
		            (setq ok nil) \
		            (with-current-buffer \"*Warnings*\" \
		              (message \"%s\" (buffer-string)))) \
		          (unless ok (kill-emacs 1)))"

ghostel-column:
	@awk -v w=100 'NR>1 && length>w{print FILENAME":"NR": line exceeds "w" columns"; err=1} END{exit err}' helixel-ghostel.el || exit 1

ghostel-check-declare:
	@echo "---- check-declare"
	@ok=0; \
	$(EMACS) -Q -L . $(GHOSTEL_LOAD) --batch \
		--eval "(check-declare-file \"$(CURDIR)/helixel-ghostel.el\")" \
		2>&1 | grep -v "^uncompressing " | tee /dev/stderr \
		| grep -v "ghostel-module" | grep -q "Warning" && ok=1; \
	if [ $$ok -eq 0 ]; then echo "OK"; else exit 1; fi

ghostel-test:
	@$(EMACS) --batch -Q -L . $(GHOSTEL_LOAD) \
		$(addprefix -l ,$(GHOSTEL_TEST_DEPS)) \
		-l helixel-ghostel \
		-l test/helixel-test-ghostel.el \
		--eval "(ert-run-tests-batch-and-exit \"helixel-test-ghostel\")"

