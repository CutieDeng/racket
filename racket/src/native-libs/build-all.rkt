#lang racket/base
(require racket/system
         racket/format
         racket/runtime-path
         racket/list
         "cmdline.rkt")

(define (get-package-names win?)
  (append
   '("pkg-config")
   (cond
    [win?
     (append
      '("sed"
        "libiconv")
      (if aarch64?
          null
          '("longdouble")))]
    [else
     null])
   (cond
    [(or win? linux?)
     '("sqlite"
       "zlib")]
    [else
     null])
   ;; OpenSSL policy is platform-split. On Linux and macOS, crypto + TLS run
   ;; entirely on the in-tree rktcrypto engine and no OpenSSL is built or
   ;; bundled. The Windows set keeps OpenSSL, because librktcrypto needs a
   ;; compiler besides MSVC there (see `rktcrypto-windows-zig` in "../lib.zuo")
   ;; and can be left out of a build; the `openssl` collection itself does not
   ;; load OpenSSL on any platform. See build.rkt for the mingw x86_64 (asm)
   ;; and arm64 (mingw-arm64 target, no-asm) cross builds, and keep
   ;; `nonwin-libs` in install.rkt consistent with the choice here.
   (if win? '("openssl-3") null)
   '("expat"
     "gettext")
   (cond
    [linux?
     '("inputproto"
       "xproto"
       "xtrans"
       "kbproto"
       "xextproto"
       "renderproto"
       "libpthread-stubs"
       "libXau"
       "xcb-proto"
       "libxcb"
       "libX11"
       "libXext"
       "libXrender"
       "freefont")]
    [else null])
   (cond
     [(or win? mac?) null]
     [else '("libuuid")])
   '("libffi"
     "glib"
     "libpng"
     "freetype"
     "fontconfig"
     "pixman"
     "cairo"
     "harfbuzz"
     "fribidi"
     "pango"
     "gmp"
     "mpfr"
     "jpeg"
     "atk")
   (if linux?
       '()
       '("poppler"))
   (cond
    [mac?
     '("libedit")]
    [else null])
   (cond
    [linux?
     '("gdk-pixbuf"
       "gtk+")]
    [else null])))

(define-runtime-path build-rkt "build.rkt")

(build-command-line)

(define package-names (get-package-names win?))

(for ([package-name (in-list package-names)])
  (printf "~a\n" (make-string 72 #\=))
  (cond
   [(file-exists? (build-path "dest" "stamps" package-name))
    (printf "Done already: ~a\n" package-name)]
   [else
    (printf "Building ~a\n" package-name)
    (parameterize ([current-namespace (make-base-namespace)]
                   [current-command-line-arguments
                    (list->vector
                     (append
                      (list (cond
                              [win? "--win"]
                              [mac? "--mac"]
                              [linux? "--linux"]
                              [else (error "missing OS")])
                            (cond
                              [i386? "--i386"]
                              [x86_64? "--x86_64"]
                              [ppc? "--ppc"]
                              [aarch64? "--aarch64"]
                              [else (error "missing arch")]))
                      (cons "--archives"
                            (add-between (map ~a archives-dirs)
                                         "--archives"))
                      (list package-name)))])
      (dynamic-require build-rkt #f))]))
