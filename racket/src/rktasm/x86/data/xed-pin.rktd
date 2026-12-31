;; The Intel XED release the two committed tables of this directory are generated from.
;; Read by x86/data/prepare-xed.sh; every entry can be overridden by the environment
;; variable named with it, so a caller can point the regeneration at another release or at a
;; checkout it already has without editing this file.
;;
;;   (KEY "VALUE" ENV-VAR)
;;
;; url      XED_URL       where prepare-xed.sh clones from
;; tag      XED_TAG       the release name; the commit is what binds, but this is also the
;;                        version prepare-xed.sh has the generators write into the tables
;; commit   XED_COMMIT    the commit prepare-xed.sh checks out; this is the pin
;; digest   XED_DIGEST    sha256 of the manifest of the files the generators read, see below
;;
;; The digest is of a manifest, not of an archive: GitHub's release tarballs are not
;; byte-stable, so there is nothing stable to hash. The manifest is, with LC_ALL=C,
;;
;;   { find datafiles -type f -print0 | sort -z | xargs -0 sha256sum
;;     sha256sum xed_mbuild.py pysrc/xed_chips_to_layers.py ; } | sha256sum
;;
;; run in the root of the checkout (prepare-xed.sh does exactly this). Those are the files the
;; two generators read: datafiles/ for both, and the two python files for the list of datafiles
;; the decoder generator follows. Nothing else in the checkout is read for the table contents.
;; The tables also carry an attribution header with a release name and a commit, and those come
;; from this pin, not from the checkout, once prepare-xed.sh has verified the digest: a checkout
;; whose datafiles hash to the digest above IS the pinned release, and reading VERSION or
;; .git/HEAD instead would make the header (and with it the bytes of both tables) depend on files
;; the digest does not cover - a release tarball has neither, a git worktree has no .git
;; directory. Run a generator by hand and it reads the checkout's own VERSION and .git/HEAD;
;; see driver/x86-xed-checkout.rkt.
;;
;; Changing the pin: set commit (and tag), clear digest to "" so prepare-xed.sh prints the one
;; it computed, put that in, then `sh x86/data/prepare-xed.sh regen` and commit the new tables
;; together with this file. `sh x86/data/prepare-xed.sh check` afterwards also compares the
;; copyright years of the new datafiles with the licence copy next to the tables (Apache-2.0
;; section 4(c)) and fails when LICENSE.xed-apache-2.0 has to be updated too. Run
;; `racket/src/crypto/asm/x86/regen-x86.sh check` afterwards as well: a different XED release can
;; change the committed kernel .S files.
(url    "https://github.com/intelxed/xed.git"                       XED_URL)
(tag    "v2026.08.23"                                               XED_TAG)
(commit "0bcb6237345c5066726dcc08b3d87928df3b5b26"                  XED_COMMIT)
(digest "9eb1a41f16872480224f63169d324f74439ba4b7a67c73e0ea4e7c6b808a60c1" XED_DIGEST)
