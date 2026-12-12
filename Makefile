EMACS ?= emacs

.PHONY: test test-elisp test-cli compile clean

test: test-elisp test-cli

test-elisp:
	$(EMACS) -Q --batch -L . -L test \
		-l test/dir-navigator-test.el \
		-f ert-run-tests-batch-and-exit

test-cli:
	sh test/test-cli-and-shells.sh

compile:
	$(EMACS) -Q --batch -L . \
		--eval "(setq byte-compile-error-on-warn t)" \
		-f batch-byte-compile \
		dir-navigator-sync.el \
		dir-navigator-zoxide.el \
		dir-navigator-os.el \
		dir-navigator-remote.el \
		dir-navigator-ui.el \
		dir-navigator.el

clean:
	rm -f *.elc test/*.elc
