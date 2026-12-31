#lang racket/base

;; Component layer for the feature-overview page: assembles the page from the
;; blocks the computation layer produced plus a manual index. Still no I/O.

(require racket/string
         racket/list
         (file "util.rkt"))

(provide page-html
         manual-list-html
         toc-html)

(define page-css #<<CSS
:root { color-scheme: light dark; }
body { margin: 0 auto; max-width: 54rem; padding: 2rem 1.25rem 4rem;
       font: 16px/1.65 -apple-system, "Segoe UI", "Noto Sans CJK SC", sans-serif; }
h1 { font-size: 1.9rem; margin: 0 0 .4rem; }
h2 { font-size: 1.35rem; margin: 2.4rem 0 .6rem; padding-bottom: .3rem;
     border-bottom: 1px solid color-mix(in srgb, currentColor 18%, transparent); }
h3 { font-size: 1.08rem; margin: 2rem 0 .4rem; }
code { font: .92em/1.4 ui-monospace, "SF Mono", Menlo, monospace;
       background: color-mix(in srgb, currentColor 8%, transparent);
       padding: .1em .3em; border-radius: .25em; }
table { border-collapse: collapse; width: 100%; margin: 1rem 0; font-size: .94rem; }
th, td { text-align: left; padding: .35rem .6rem;
         border-bottom: 1px solid color-mix(in srgb, currentColor 14%, transparent); }
th { font-weight: 600; }
ul { padding-left: 1.3rem; }
li { margin: .3rem 0; }
a { color: inherit; text-underline-offset: .18em; }
nav.toc { margin: 1.5rem 0 2rem; font-size: .94rem; columns: 2; column-gap: 2rem; }
nav.toc a { display: block; padding: .12rem 0; text-decoration: none; }
nav.toc a:hover { text-decoration: underline; }
.lede { font-size: 1.05rem; }
.manuals { margin: 1rem 0; padding: 0; list-style: none; }
.manuals li { display: flex; gap: .6rem; align-items: baseline;
              border-bottom: 1px solid color-mix(in srgb, currentColor 10%, transparent);
              padding: .4rem 0; }
.manuals .name { flex: 1 1 auto; }
.manuals .kind { font-size: .82rem; opacity: .7; white-space: nowrap; }
footer { margin-top: 3rem; font-size: .9rem; opacity: .75; }
CSS
  )

;; toc-html : (listof block) hash -> string
;; One link per entry heading, with the ids the body uses, so the two cannot
;; drift apart, and with the same inline rendering, so a title written with
;; `code` or **bold** does not show its markup here.
(define (toc-html blocks anchors)
  (define entries
    (for/list ([b (in-list blocks)]
               [i (in-naturals)]
               #:when (and (eq? 'heading (car b)) (= 3 (cadr b))))
      (cons i (caddr b))))
  (if (null? entries)
      ""
      (string-append
       "<nav class=\"toc\">\n"
       (apply string-append
              (for/list ([e (in-list entries)])
                (format "  <a href=\"#~a\">~a</a>\n"
                        (hash-ref anchors (car e) (lambda () (heading-anchor (cdr e))))
                        (inline->html (cdr e)))))
       "</nav>\n")))

;; manual-list-html : (listof (list string string string)) -> string
;; Each entry is (relative-url title kind).
(define (manual-list-html manuals)
  (if (null? manuals)
      ""
      (string-append
       "<ul class=\"manuals\">\n"
       (apply string-append
              (for/list ([m (in-list manuals)])
                (format "  <li><span class=\"name\"><a href=\"~a\">~a</a></span><span class=\"kind\">~a</span></li>\n"
                        (escape-html (first m)) (escape-html (second m)) (escape-html (third m)))))
       "</ul>\n")))

;; page-html : string (listof block) (listof manual) string #:rendered-by string
;;              -> string
(define (page-html title blocks manuals upstream-url #:rendered-by rendered-by)
  (define anchors (anchor-table blocks))
  (define (level-1? i)
    (define b (list-ref blocks i))
    (and (eq? 'heading (car b)) (= 1 (cadr b))))
  (string-append
   "<!DOCTYPE html>\n<html lang=\"zh-Hans\">\n<head>\n"
   "<meta charset=\"utf-8\">\n"
   "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
   "<title>" (escape-html title) "</title>\n"
   "<style>\n" page-css "\n</style>\n"
   "</head>\n<body>\n"
   (blocks->html blocks anchors level-1?)
   (if (null? manuals)
       ""
       (string-append "<h2>手册</h2>\n"
                      "<p class=\"lede\">以下手册由本分支的源码渲染，其中指向上游手册的交叉引用会跳转到 "
                      "<a href=\"" (escape-html upstream-url) "\">" (escape-html upstream-url) "</a>。</p>\n"
                      (manual-list-html manuals)))
   "<h2>特性清单</h2>\n"
   (toc-html blocks anchors)
   (blocks->html blocks anchors (lambda (i) (not (level-1? i))))
   "<footer>本页由 <code>.github/pages/main.rkt</code> 从仓库里的 <code>v9.4-dev-features.md</code> 生成。"
   ;; The title names the branch's version; the manuals are rendered by a
   ;; release package of that series, which is not always the same version.
   ;; A page that lists no manual has nothing to say it about.
   (if (null? manuals)
       ""
       (string-append "手册由 Racket <code>" (escape-html rendered-by) "</code> 的发行包渲染。"))
   "</footer>\n"
   "</body>\n</html>\n")
  ) ; end page-html
