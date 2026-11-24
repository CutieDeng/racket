;; (suite name reason): tests whose result depends on something outside the tree.
;; A regression or a new failure of one of these is reported by the gate but does
;; not make it exit nonzero. Keep the list short and say what the dependency is.
("rt" "pkgs/racket-test/tests/openssl/test-secure.rkt" "connects to badssl.com hosts with a 10 s limit")
("rt" "pkgs/racket-test/tests/racket/stress/vector.rkt" "needs measurable CPU time per slice; fails on an idle fast machine")
("rt" "pkgs/racket-test/tests/openssl/test-system-trust.rkt" "connects to example.com and badssl.com hosts")
("rt" "pkgs/racket-test/tests/racket/udp-dns.rkt" "resolves and contacts outside hosts")
