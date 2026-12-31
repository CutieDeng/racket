;; Configuration for the feature site. The workflow passes nothing of its own:
;; every choice the build makes is here.
((base . "4b7b4b263ce678bde0c1c124d0bac2cdd7a73bc9") ; the commit upstream v9.4 tags, where this branch starts
 (features . "v9.4-dev-features.md")
 (title . "Racket 9.4.2 自研特性")
 (upstream-url . "https://docs.racket-lang.org/")
 (roots "pkgs/racket-doc/scribblings/reference/reference.scrbl"
        "pkgs/net-doc/net/scribblings/net.scrbl")
 ;; Gates: the build fails rather than publishing a site with no cross
 ;; references or a site that would not fit GitHub Pages.
 ;; The probe drops a document whose packages are missing. A collapse to a
 ;; handful of manuals means the renderer lost the documentation sources, not
 ;; that the branch changed less.
 (min-manuals . 15)
 (min-xref-documents . 100)
 ;; Measured: 19216 in CI against an upstream 9.4 documentation tree, 19209
 ;; here against a 9.3.38 one. The floor is four fifths of that, which a
 ;; drifting upstream does not cross but a broken redirect does.
 (min-upstream-links . 15000)
 ;; Unresolved references are identifiers this branch documents that upstream
 ;; does not: they render as plain text. A jump well past the usual count means
 ;; the cross-reference tree stopped matching.
 (max-undefined-tags . 600)
 (max-site-bytes . 943718400))
