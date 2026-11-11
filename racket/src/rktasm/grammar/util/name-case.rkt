#lang racket/base

;; ============================================================
;; grammar/util/name-case.rkt - 操作数里名字的大小写混写 (纯)
;; ============================================================
;;
;; GNU as 查下面几类名字时只认全小写或全大写 (lsl、LSL 收, Lsl、lSl 拒), clang 不分大小写;
;; 按验收规则混写不收 (评审 2 V-24)。2026-11-11 用 GNU as 2.42 逐类探测:
;;   寄存器名  sp wsp xzr wzr fp lr ip0 ip1 za zt0 za0-za15 (可带 h/v) pn0-pn15
;;             (单字母加编号的 X0、V1 写不出混写)
;;   条件      csel/ccmp/cset ... 的操作数 (b.Eq 的后缀两者都收, 不在此列)
;;   移位/扩展 lsl lsr asr ror msl uxt[bhwx] sxt[bhwx], 以及 mul (cntd x0, all, Mul #2;
;;             mul vl 的 vl 不分大小写)
;;   屏障选项  DMB/DSB/ISB
;;   预取操作  PRFM/PRFUM (SVE 的 prfb 一类与 RPRFM 不分大小写)
;;   提示选项  BTI 的 jc、PSB/TSB 的 csync、GCSB 的 dsync、STSHH 的 keep/strm、SHUH 的 ph
;;             (STSHH、SHUH 与 PRFM 的 ir 按 GNU as 2.47)
;; 不分大小写的 (不查): 系统寄存器、DC/IC/AT/TLBI 操作、MSR 的 PSTATE 字段、SVE 模式 (Vl64、
;; Pow2)、vgx2/vgx4、/Z /M、SMSTART/SMSTOP 的 sm/za、重定位名 (:Lo12:)、元素后缀 (.4S)。
;;
;; 符号 (标号、重定位的符号) 的大小写有意义, 不查:
;;   - ":" "=" "@" "." 之后的词 (重定位 :lo12:Sym、=Sym、Sym@PAGE 的 PAGE、元素后缀、虚拟寄存器
;;     x.Name 的名字), "@" ":" 之前的词, 后跟 +/- 的词 (Sym+8)
;;   - last-label?: 最后一个操作数是标号 (前端判定, MRS 的 <label> 只在最后): 不查最后一个操作数
;;
;; operand-name-case-mismatch: 助记符 (小写) × 操作数文本 (原样) × last-label? -> 混写的词 | #f

(provide operand-name-case-mismatch)

(define register-rx
  #px"^(?:sp|wsp|xzr|wzr|fp|lr|ip[01]|za|zt0|za(?:[0-9]|1[0-5])[hv]?|pn(?:[0-9]|1[0-5]))$")
(define condition-rx
  #px"^(?:eq|ne|cs|hs|cc|lo|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al|nv|none|any|nlast|last|first|nfrst|pmore|plast|tcont|tstop|ul)$")
(define operator-rx #px"^(?:lsl|lsr|asr|ror|msl|[su]xt[bhwx]|mul)$")
(define barrier-rx #px"^(?:sy|st|ld|(?:ish|nsh|osh)(?:st|ld)?|(?:sy|ish|nsh|osh)nxs)$")
(define prefetch-rx #px"^(?:(?:pld|pli|pst)(?:l[123]|slc)(?:keep|strm)|ir)$")
(define hint-rx #px"^(?:jc|csync|dsync|keep|strm|ph)$")

;; 只按全小写或全大写查表的名字 (小写的词 w, 助记符 m)
(define (case-sensitive-name? m w)
  (cond
    [(member m '("smstart" "smstop")) #f]
    [(regexp-match? register-rx w) #t]
    [(regexp-match? condition-rx w) #t]
    [(regexp-match? operator-rx w) #t]
    [(member m '("dmb" "dsb" "isb")) (regexp-match? barrier-rx w)]
    [(member m '("prfm" "prfum")) (regexp-match? prefetch-rx w)]
    [(member m '("bti" "psb" "tsb" "gcsb" "stshh" "shuh")) (regexp-match? hint-rx w)]
    [else #f]))

(define (mixed-case? s)
  (and (for/or ([ch (in-string s)]) (char-upper-case? ch))
       (for/or ([ch (in-string s)]) (char-lower-case? ch))))

;; 顶层逗号 (不在 [] {} 内) 分开的最后一个操作数的起点
(define (last-operand-start s)
  (for/fold ([depth 0] [start 0] #:result start)
            ([ch (in-string s)] [i (in-naturals)])
    (case ch
      [(#\[ #\{) (values (add1 depth) start)]
      [(#\] #\}) (values (max 0 (sub1 depth)) start)]
      [(#\,) (values depth (if (zero? depth) (add1 i) start))]
      [else (values depth start)])))

(define word-rx #px"(?<![A-Za-z0-9_.$:=@])[A-Za-z_][A-Za-z0-9_]*(?![A-Za-z0-9_$@:]|\\s*[-+])")

(define (operand-name-case-mismatch mnemonic operands last-label?)
  ;; 带引号的符号名换成空格 (长度不变, 位置不变)
  (define s (regexp-replace* #px"\"[^\"]*\"" operands (lambda (all) (make-string (string-length all) #\space))))
  (define limit (if last-label? (last-operand-start s) (string-length s)))
  (for/first ([p (in-list (regexp-match-positions* word-rx s))]
              #:when (< (car p) limit)
              [w (in-value (substring s (car p) (cdr p)))]
              #:when (mixed-case? w)
              #:when (case-sensitive-name? mnemonic (string-downcase w)))
    w))
