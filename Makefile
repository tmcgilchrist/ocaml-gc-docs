# Build and check the OCaml 5 GC companion document.
#
#   make check     lint the Notes in the OCaml tree and every link in the book
#   make html      render the book with mdbook into build/html
#   make pdf       render the book with pandoc + xelatex into build/ocaml-gc.pdf
#   make tags      write an Emacs TAGS file of Note definitions into $(OCAML)
#   make test      run the ocaml-notes test suite
#
# Variables:
#   OCAML     the OCaml source checkout the book describes (default ./ocaml)
#   REPO      the GitHub repository that holds HEAD of $(OCAML), as
#             OWNER/NAME (default ocaml/ocaml). Links into the source go to
#             https://github.com/$(REPO)/blob/<HEAD of $(OCAML)>, so set it to
#             the fork that carries the Notes, e.g. REPO=tmcgilchrist/ocaml.
#   URL_BASE  overrides the whole link prefix, if REPO is not enough.
#   SITE_URL  the path the HTML is served under, e.g. /ocaml-gc-docs/trunk/
#             (needed for the 404 page when publishing; see site/README.md)

OCAML    ?= ocaml
BUILD    ?= build
NOTES    := tools/ocaml-notes/_build/default/bin/main.exe
CHAPTERS := $(shell sed -n 's/^.*(\([0-9a-z-]*\.md\)).*$$/\1/p' doc/SUMMARY.md)
MAINFONT ?= STIXGeneral
MONOFONT ?= Menlo

REPO     ?= ocaml/ocaml

URL_FLAG := --repo $(REPO) $(if $(URL_BASE),--url-base $(URL_BASE),)

.PHONY: all check check-notes check-doc render html pdf tags test clean \
        $(NOTES)

all: check html pdf

$(NOTES):
	cd tools/ocaml-notes && dune build

check: check-notes check-doc

# As GHC's linters/lint-notes/check.sh: fail on duplicate Notes and on
# broken references that are not in the baseline. Run with ACCEPT=1 to
# update the baseline.
check-notes: $(NOTES)
	$(NOTES) --root $(OCAML) check --expected expected-broken-note-refs \
	  $(if $(ACCEPT),--accept,)

check-doc: $(NOTES)
	$(NOTES) --root $(OCAML) --doc doc doc-check

render: $(NOTES)
	rm -rf $(BUILD)/md
	$(NOTES) --root $(OCAML) --doc doc --out $(BUILD)/md $(URL_FLAG) doc-render

html: render
	$(if $(SITE_URL),MDBOOK_OUTPUT__HTML__SITE_URL=$(SITE_URL)) mdbook build

pdf: render
	cd $(BUILD)/md && pandoc $(CHAPTERS) \
	  --from markdown+gfm_auto_identifiers-implicit_figures \
	  --lua-filter ../../tools/pandoc/links.lua \
	  --pdf-engine=xelatex --toc --toc-depth=2 \
	  --metadata title="The OCaml 5 Garbage Collector" \
	  --metadata subtitle="A companion to the runtime source" \
	  --metadata author="Tim McGilchrist" \
	  -V documentclass=report -V geometry:margin=2.5cm -V fontsize=10pt \
	  -V mainfont="$(MAINFONT)" -V monofont="$(MONOFONT)" \
	  -V monofontoptions=Scale=0.85 -V colorlinks=true \
	  -o ../ocaml-gc.pdf

tags: $(NOTES)
	$(NOTES) --root $(OCAML) tags --tags $(OCAML)/TAGS

test:
	cd tools/ocaml-notes && dune test

clean:
	rm -rf $(BUILD)
	cd tools/ocaml-notes && dune clean
