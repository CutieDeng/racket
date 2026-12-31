#lang racket/base

;; Computation layer for the feature-overview page: text in, text out, no I/O.
;; The input is the subset of Markdown that v9.4-dev-features.md uses, plus the
;; forms a later edit of that file is likely to introduce: fenced code, nested
;; and continued bullets, several tables, and code spans inside bold text.

(require racket/string
         racket/list)

(provide escape-html
         parse-inline
         inline->html
         parse-blocks
         blocks->html
         anchor-table
         heading-anchor
         local-references)

;; ------------------------------------------------------- support references

;; local-references : string -> (listof string)
;; The files a rendered page or style sheet asks the browser for from its own
;; directory: href and src in a page, an import rule in a style sheet. A name
;; that carries a slash, a scheme or a query points somewhere else and is not
;; one of these, and neither is a link into another manual.
(define (local-references text)
  (remove-duplicates
   (append (regexp-match* #px"(?:href|src)=\"([^\"/:?#]+[.](?:css|js))\"" text #:match-select cadr)
           (regexp-match* #px"@import[ \t]+url[(]\"([^\"/:?#]+[.]css)\"[)]" text #:match-select cadr))))

;; ---------------------------------------------------------------- escaping

(define (escape-html s)
  (regexp-replaces s '((#rx"&" "\\&amp;")
                       (#rx"<" "\\&lt;")
                       (#rx">" "\\&gt;"))))

;; ------------------------------------------------------------------ inline

;; A span is (cons 'text string), (cons 'code string) or (cons 'bold string);
;; the body of a bold span is itself inline text, which inline->html re-parses.
(define inline-rx #px"`[^`]*`|\\*\\*.+?\\*\\*")

;; parse-inline : string -> (listof span)
(define (parse-inline s)
  (let loop ([pos 0] [acc '()])
    (define m (regexp-match-positions inline-rx s pos))
    (cond
      [(not m)
       (reverse (if (< pos (string-length s))
                    (cons (cons 'text (substring s pos)) acc)
                    acc))]
      [else
       (define start (caar m))
       (define end (cdar m))
       (define piece (substring s start end))
       (define acc*
         (cons (if (char=? #\` (string-ref piece 0))
                   (cons 'code (substring piece 1 (sub1 (string-length piece))))
                   (cons 'bold (substring piece 2 (- (string-length piece) 2))))
               (if (> start pos)
                   (cons (cons 'text (substring s pos start)) acc)
                   acc)))
       (loop end acc*)]
      ) ; end cond
    ) ; end loop
  ) ; end parse-inline

;; inline->html : string -> string
(define (inline->html s)
  (apply string-append
         (for/list ([span (in-list (parse-inline s))])
           (case (car span)
             [(code) (string-append "<code>" (escape-html (cdr span)) "</code>")]
             [(bold) (string-append "<strong>" (inline->html (cdr span)) "</strong>")]
             [else (escape-html (cdr span))]))))

;; ------------------------------------------------------------------ blocks

;; A block is one of
;;   (list 'heading level text)
;;   (list 'bullets (listof string))
;;   (list 'table (listof string) (listof (listof string)))
;;   (list 'code-block language (listof string))
;;   (list 'para string)

(define heading-rx #px"^(#{1,6}) +(.*[^ ]) *$")
(define bullet-rx #px"^(-|\\*) +(.*)$")
(define indented-rx #px"^( {1,})(.*[^ ]) *$")
(define fence-rx #px"^(```|~~~) *([A-Za-z0-9_+-]*) *$")
(define table-sep-rx #px"^\\|[-: |]+\\|$")

;; split-row : string -> (listof string)
;; Splits a table row on the pipes that are not inside a code span.
(define (split-row line)
  (define len (string-length line))
  (let loop ([i 0] [start 0] [in-code? #f] [cells '()])
    (cond
      [(= i len) (reverse (cons (substring line start i) cells))]
      [(char=? #\` (string-ref line i)) (loop (add1 i) start (not in-code?) cells)]
      [(and (char=? #\| (string-ref line i)) (not in-code?))
       (loop (add1 i) (add1 i) in-code? (cons (substring line start i) cells))]
      [else (loop (add1 i) start in-code? cells)]
      ) ; end cond
    ) ; end loop
  ) ; end split-row

(define (table-cells line)
  (define parts (map string-trim (split-row line)))
  ;; a row written as |a|b| has an empty first and last cell
  (let* ([parts (if (and (pair? parts) (string=? "" (car parts))) (cdr parts) parts)]
         [parts (if (and (pair? parts) (string=? "" (last parts))) (drop-right parts 1) parts)])
    parts))

(define (table-row? line)
  (and (> (string-length line) 0) (char=? #\| (string-ref line 0))))

;; parse-blocks : (listof string) -> (listof block)
(define (parse-blocks lines)
  (let loop ([lines lines] [acc '()])
    (cond
      [(null? lines) (reverse acc)]
      [else
       (define line (car lines))
       (define rest (cdr lines))
       (cond
         ;; fenced code: everything up to the closing fence is kept verbatim
         [(regexp-match fence-rx line)
          => (lambda (m)
               (define fence (cadr m))
               (define lang (caddr m))
               (let gather ([lines rest] [body '()])
                 (cond
                   [(null? lines) (loop '() (cons (list 'code-block lang (reverse body)) acc))]
                   [(string-prefix? (car lines) fence)
                    (loop (cdr lines) (cons (list 'code-block lang (reverse body)) acc))]
                   [else (gather (cdr lines) (cons (car lines) body))]
                   ) ; end cond of gather
                 ) ; end gather
               )]
         [(string=? "" (string-trim line)) (loop rest acc)]
         [(regexp-match heading-rx line)
          => (lambda (m)
               (loop rest (cons (list 'heading (string-length (cadr m)) (caddr m)) acc)))]
         ;; bullets: an indented line continues the item above it
         [(regexp-match bullet-rx line)
          (let gather ([lines lines] [items '()])
            (cond
              [(and (pair? lines) (regexp-match bullet-rx (car lines)))
               => (lambda (m) (gather (cdr lines) (cons (caddr m) items)))]
              [(and (pair? lines) (pair? items) (regexp-match indented-rx (car lines)))
               => (lambda (m)
                    (define text (caddr m))
                    (gather (cdr lines)
                            (cons (if (regexp-match bullet-rx text)
                                      ;; a nested bullet joins its parent item
                                      (string-append (car items) " " (cadr (cdr (regexp-match bullet-rx text))))
                                      (string-append (car items) " " text))
                                  (cdr items))))]
              [else (loop lines (cons (list 'bullets (reverse items)) acc))]
              ) ; end cond of gather
            ) ; end gather
          ]
         [(table-row? line)
          (let gather ([lines lines] [rows '()])
            (cond
              [(and (pair? lines) (table-row? (car lines)))
               (gather (cdr lines)
                       (if (regexp-match? table-sep-rx (car lines))
                           rows
                           (cons (table-cells (car lines)) rows)))]
              [else
               (define all (reverse rows))
               (loop lines (cons (list 'table
                                       (if (pair? all) (car all) '())
                                       (if (pair? all) (cdr all) '()))
                                 acc))]
              ) ; end cond of gather
            ) ; end gather
          ]
         [else (loop rest (cons (list 'para line) acc))]
         ) ; end inner cond
       ]
      ) ; end outer cond
    ) ; end loop
  ) ; end parse-blocks

;; ------------------------------------------------------------------ anchors

;; heading-anchor : string -> string
;; The id a heading would like: its leading entry number when it has one, so
;; that links do not move when a title is reworded.
(define (heading-anchor text)
  (define m (regexp-match #px"^([0-9]+)[.]" text))
  (if m
      (string-append "f" (cadr m))
      (string-append "s" (number->string (abs (equal-hash-code text))))))

;; anchor-table : (listof block) -> hash
;; Maps a block's position to the id it is given, with later collisions
;; suffixed, so that no two headings in one page share an id and the table of
;; contents and the body agree on every link.
(define (anchor-table blocks)
  (define used (make-hash))
  (for/hash ([b (in-list blocks)]
             [i (in-naturals)]
             #:when (eq? 'heading (car b)))
    (define want (heading-anchor (caddr b)))
    (define n (hash-ref used want 0))
    (hash-set! used want (add1 n))
    (values i (if (zero? n) want (format "~a-~a" want (add1 n))))))

;; ------------------------------------------------------------------- HTML

;; blocks->html : (listof block) [hash] [(-> integer boolean)] -> string
;; The hash comes from anchor-table over the whole document, so ids stay
;; unique even when only part of the document is rendered here.
(define (blocks->html blocks
                      [anchors (anchor-table blocks)]
                      [keep? (lambda (i) #t)])
  (apply string-append
         (for/list ([b (in-list blocks)]
                    [i (in-naturals)]
                    #:when (keep? i))
           (case (car b)
             [(heading)
              (define level (cadr b))
              (format "<h~a id=\"~a\">~a</h~a>\n"
                      level (hash-ref anchors i (lambda () (heading-anchor (caddr b))))
                      (inline->html (caddr b)) level)]
             [(bullets)
              (string-append "<ul>\n"
                             (apply string-append
                                    (for/list ([item (in-list (cadr b))])
                                      (format "  <li>~a</li>\n" (inline->html item))))
                             "</ul>\n")]
             [(code-block)
              (format "<pre><code~a>~a</code></pre>\n"
                      (if (string=? "" (cadr b))
                          ""
                          (format " class=\"language-~a\"" (escape-html (cadr b))))
                      (string-join (map escape-html (caddr b)) "\n"))]
             [(table)
              (string-append
               "<table>\n<thead><tr>"
               (apply string-append
                      (for/list ([cell (in-list (cadr b))])
                        (format "<th>~a</th>" (inline->html cell))))
               "</tr></thead>\n<tbody>\n"
               (apply string-append
                      (for/list ([row (in-list (caddr b))])
                        (string-append
                         "<tr>"
                         (apply string-append
                                (for/list ([cell (in-list row)])
                                  (format "<td>~a</td>" (inline->html cell))))
                         "</tr>\n")))
               "</tbody>\n</table>\n")]
             [else (format "<p>~a</p>\n" (inline->html (cadr b)))]
             ) ; end case
           ) ; end for/list
         ) ; end string-append
  ) ; end blocks->html
