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
#   URL_BASE  where links into the source point; default
#             https://github.com/ocaml/ocaml/blob/<HEAD of $(OCAML)>.
#             Set it to a fork's blob URL when the Notes are on an unmerged
#             branch, e.g. URL_BASE=https://github.com/<you>/ocaml/blob/gc-notes

OCAML    ?= ocaml
BUILD    ?= build
NOTES    := tools/ocaml-notes/_build/default/bin/main.exe
CHAPTERS := $(shell sed -n 's/^.*(\([0-9a-z-]*\.md\)).*$$/\1/p' doc/SUMMARY.md)
MAINFONT ?= STIXGeneral
MONOFONT ?= Menlo

URL_FLAG := $(if $(URL_BASE),--url-base $(URL_BASE),)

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
	mdbook build

pdf: render
	cd $(BUILD)/md && pandoc $(CHAPTERS) \
	  --from markdown+gfm_auto_identifiers-implicit_figures \
	  --lua-filter ../../tools/pandoc/links.lua \
	  --pdf-engine=xelatex --toc --toc-depth=2 \
	  --metadata title="The OCaml 5 Garbage Collector" \
	  --metadata subtitle="A companion to the runtime source" \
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
