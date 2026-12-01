#lang info

;; In-tree copy of the `draw-lib` package, taken from an installed
;; copy of the package (compiled files left out). The installed copy's
;; `package-original-source` field, which this file no longer defines,
;; was
;;   git://github.com/racket/draw/?path=draw-lib#efefd7c4ad3d9a6c8720bb50571069fe9f1d2089
;; (path draw-lib, commit efefd7c4ad3d9a6c8720bb50571069fe9f1d2089).
;;
;; Local changes relative to that source: not checked. No copy of that
;; commit was at hand to compare with.
;;
;; The platform packages that `deps` names carry the native libraries
;; (Cairo, Pango, GLib, FreeType, Fontconfig, libpng, libjpeg, ...).
;; They are not carried in this tree, and an in-place build does not
;; install them, so `racket/draw` fails to load there (the first
;; library it asks for is missing) until the package for the platform
;; is installed, e.g. `raco pkg install draw-aarch64-macosx-3` on
;; AArch64 macOS. Modules that do not use the native libraries, such
;; as `racket/draw/gif`, load without them.
;;
;; The release packaging removes dependency entries from this file by
;; exact text, each of which has to occur exactly once: keep each
;; entry's spelling, and do not repeat an entry in a comment.

(define collection 'multi)

(define deps
  '(("base" #:version "8.17.0.3")
    ("draw-i386-macosx-3" #:platform "i386-macosx")
    ("draw-x86_64-macosx-3" #:platform "x86_64-macosx")
    ("draw-ppc-macosx-3" #:platform "ppc-macosx")
    ("draw-aarch64-macosx-3" #:platform "aarch64-macosx")
    ("draw-win32-i386-3" #:platform "win32\\i386")
    ("draw-win32-x86_64-3" #:platform "win32\\x86_64")
    ("draw-win32-arm64-3" #:platform "win32\\arm64")
    ("draw-x86_64-linux-natipkg-3" #:platform "x86_64-linux-natipkg")
    ("draw-x11-x86_64-linux-natipkg" #:platform "x86_64-linux-natipkg")
    ("draw-ttf-x86_64-linux-natipkg" #:platform "x86_64-linux-natipkg")
    ("draw-aarch64-linux-natipkg-3" #:platform "aarch64-linux-natipkg")
    ("draw-x11-aarch64-linux-natipkg" #:platform "aarch64-linux-natipkg")
    ("draw-ttf-aarch64-linux-natipkg" #:platform "aarch64-linux-natipkg")))

(define pkg-desc "implementation (no documentation) part of \"draw\"")

(define pkg-authors '(mflatt))

(define version "1.24")

(define license '(Apache-2.0 OR MIT))
