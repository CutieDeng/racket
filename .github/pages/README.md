# Feature site

Builds the site published at GitHub Pages: an overview page generated from
`v9.4-dev-features.md` plus the Scribble manuals this branch adds or changes.
Cross references into manuals the site does not carry are redirected to the
upstream documentation, so the site stays at tens of megabytes instead of
carrying the whole manual set.

## Build it locally

```sh
racket .github/pages/build-site.rkt --out _site --xref "$(racket -e '(require setup/dirs) (display (find-doc-dir))')"
```

`--xref` is a directory of rendered Racket documentation, used only for its
`out*.sxref` files: it is what lets a single chapter be rendered on its own and
still resolve the identifiers it refers to. **Point it at an upstream
installation.** With this fork's own rendered docs the branch's own chapters are
in that tree too, so references to them would resolve there and then be
rewritten to `docs.racket-lang.org`, where they do not exist. `build-site.rkt`
fails the build when it finds such a link, but an upstream tree avoids the
situation entirely.

Pass `--racket` when the Racket that should render is not the one
on `PATH`, and `--no-probe` to keep documents that do not load.

## Files

| File | Layer | What it does |
|---|---|---|
| `util.rkt` | computation | the Markdown subset the feature list uses, to HTML |
| `component.rkt` | component | page assembly: style, manual list, table of contents |
| `main.rkt` | driver | writes `index.html` |
| `manual-set.rkt` | component | picks which documents to render |
| `xref-from-dir.rkt` | component | cross-reference input for `scribble/run ++xref-in` |
| `build-site.rkt` | driver | select, render, write the page, check the gates |
| `collection-roots.rkt` | component | which in-tree packages a minimal install must see |
| `site.rktd` | data | base revision, manual roots, upstream URL, gates |
| `tests/util-test.rkt` | test | 39 cases over the computation layer and the real feature list |

## What the renderer needs

The released packages carry the base distribution only: no `scribble-lib`, no
documentation sources. `collection-roots.rkt` works out which packages under
`pkgs/` the documentation needs, by closing over each one's `deps` and
`build-deps`, and the workflow puts them on `PLTCOLLECTS`. Rendering then goes
through `racket -l- scribble/run` rather than `raco scribble`, because the
`raco` command table is built by a setup pass that never runs here.

## Which manuals the site carries

`manual-set.rkt` starts from `git diff --name-status <base> HEAD -- *.scrbl`,
where `<base>` is the upstream revision this branch starts from, and then

1. leaves out the manual roots listed in `site.rktd` (`reference.scrbl` and
   `net.scrbl`), because rendering a root renders a whole upstream manual;
2. leaves out any document another selected document already includes through
   `include-section`, which is why the five new data-structure chapters appear
   inside `data` ("Datatypes") rather than as five separate manuals — rendering
   both a container and its sections in one run makes Scribble write to the same
   paths twice and fail;
3. with `--probe`, leaves out documents whose `doc` export does not load. In a
   minimal in-tree build that drops `futures.scrbl` (needs `future-visualizer`),
   `places.scrbl` (needs `distributed-places`) and `sandbox.scrbl`. A run with
   the full package set keeps them. One document that does not load stops the
   whole render, so this is a gate, not a convenience.

When a document is dropped this way, the documents it was standing in for are
rendered on their own instead, so a package missing from the build costs one
chapter rather than every chapter underneath it.

Two tables written with no blank line between them are read as one table, with
the second table's header row becoming a row of the first. The feature list has
one table; separate any further ones with a blank line.

## Gates

`build-site.rkt` refuses to produce a site when the cross-reference tree has
fewer than `min-xref-documents` documents, when fewer than `min-upstream-links`
references were redirected, when any link points at a manual that exists only in
this branch, or when the site is larger than `max-site-bytes`. The numbers are
in `site.rktd`; GitHub Pages itself allows 1 GB.

`_site/build-report.rktd` records what was built.
