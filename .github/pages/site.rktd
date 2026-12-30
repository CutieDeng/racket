;; Configuration for the feature site. The workflow passes nothing of its own:
;; every choice the build makes is here.
((base . "2dc3d59c161d2576df82e1ecbf2fe9bd96dc2c90") ; upstream v9.4, where this branch starts
 (features . "v9.4-dev-features.md")
 (title . "Racket 9.4.1 自研特性")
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
 (min-upstream-links . 5000)
 ;; Unresolved references are identifiers this branch documents that upstream
 ;; does not: they render as plain text. A jump well past the usual count means
 ;; the cross-reference tree stopped matching.
 (max-undefined-tags . 600)
 (max-site-bytes . 943718400))
