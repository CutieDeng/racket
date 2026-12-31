#lang racket/base
(require "../../driver/wiring-x86.rkt")   ; 装配组件的接口 (docs/design-structure.md §5)
;; Host-side checks for the x86 operation scheduler (no x86 hardware needed):
;;   racket test/x86/sched-tests.rkt
;; What they assert: the output is a permutation of the input, every dependency the DAG has is
;; kept (registers, each flag on its own, memory), barriers are not crossed, the same input
;; gives the same output, and the model file data/latency-znver5.rktd parses and has the values
;; the report measured.
(require racket/list racket/match racket/string rackunit racket/runtime-path
         "../../x86/util/parse.rkt" "../../x86/component/spec.rkt" "../../x86/util/schedule.rkt"
         "../../x86/util/regkey.rkt"
         "../../system/util/config.rkt"
         (only-in "../../pipeline/util/sched-model.rkt" current-sched-model sched-model-issue-width
                  sched-model-name model-latency model-port model-port-capacity))

;; The instruction table x86/data/xed-x86.rktd is generated from a checkout of Intel XED by
;; driver/x86-xed-convert.rkt and is committed, so a complete checkout has it. Without it nothing here can
;; run: say so and stop, as a skip (the same as test/x86/alloc-tests.rkt).
(define-runtime-path spec-file "../../x86/data/xed-x86.rktd")
(unless (file-exists? spec-file)
  (printf "SKIP (未运行): sched-tests: ~a 不存在 (生成表, 应已入库; 用 sh x86/data/prepare-xed.sh regen 再生成)\n"
          (simplify-path spec-file))
  (when (getenv "ASMP_REQUIRE_NATIVE")
    (eprintf "ASMP_REQUIRE_NATIVE 已设, 但 sched-tests 跑不了\n")
    (exit 1))
  (exit 0))

(define failures 0)
(current-check-handler (let ([h (current-check-handler)]) (lambda (e) (set! failures (add1 failures)) (h e))))

;; the section config the checks run with: the default one of the x86 entry
(define cfg (default-x86-schedule))
;; the model the section config names, read by the component through the x86-schedule interface
(define the-model (x86-schedule-model))
(define (with-model thunk) (parameterize ([current-sched-model the-model]) (thunk)))

(define (fn-of src) (findf fn? (parse-string src 'test)))
(define (body-text f) (for/list ([x (fn-body f)]) (if (instr? x) (instr-text x) (format "~a:" (label-name x)))))
(define (scheduled src [c cfg]) (body-text (schedule-fn (fn-of src) c the-model)))
(define (original src) (body-text (fn-of src)))

;; ---------------------------------------------------------------- 1. the model file
(let ([m the-model])
  (check-equal? (sched-model-name m) 'znver5)
  (check-equal? (sched-model-issue-width m) 8)
  ;; the measured values the report records, so that an edit to the file that contradicts the
  ;; measurements fails here
  (check-equal? (model-latency m 'add) 1)
  (check-equal? (model-latency m 'imul) 3)
  (check-equal? (model-latency m 'vpaddd) 2)
  (check-equal? (model-latency m 'vpclmulqdq) 5)
  (check-equal? (model-latency m 'vextracti32x4) 5)
  (check-equal? (model-latency m 'vextracti64x4) 4)
  (check-equal? (model-latency m '*load*) 4)
  (check-equal? (model-latency m 'vaesenc) 4)
  (check-equal? (model-latency m 'vpclmulqdq) 5)
  (check-equal? (model-latency m 'sha256msg2) 6)
  (check-equal? (model-port m 'vaesenc) 'aes)
  (check-equal? (model-port m 'mov) 'int)
  (check-equal? (model-port-capacity m 'int) 6)
  (check-equal? (model-port-capacity m 'aes) 2)
  (check-equal? (model-port-capacity m 'clmul) 1))

;; ---------------------------------------------------------------- 2. a permutation, nothing lost
(define chain-src "
.function f export (
  in: q.a, q.b
  out: q.r
)
  imul q.a, q.b
  add q.b, 3
  imul q.b, q.a
  mov q.r, q.b
  xor q.t, q.t
  add q.r, q.t
  ret
.end")
(let ([before (original chain-src)] [after (with-model (lambda () (scheduled chain-src)))])
  (check-equal? (sort (remove "ret" before) string<?) (sort (remove "ret" after) string<?)
                "the schedule is a permutation of the input")
  (check-equal? (last before) "ret")
  (check-equal? (last after) "ret"))

;; ---------------------------------------------------------------- 3. register dependencies kept
;; a value cannot be read before it is written, nor overwritten before its last read
(define (position l s) (for/first ([x l] [i (in-naturals)] #:when (equal? x s)) i))
(let ([after (with-model (lambda () (scheduled chain-src)))])
  (check-true (< (position after "imul q.a, q.b") (position after "imul q.b, q.a"))
              "RAW on q.a is kept")
  (check-true (< (position after "imul q.a, q.b") (position after "add q.b, 3"))
              "WAR on q.b is kept")
  (check-true (< (position after "xor q.t, q.t") (position after "add q.r, q.t"))
              "RAW on q.t is kept"))

;; ---------------------------------------------------------------- 4. flags, one at a time
;; an adc chain stays in order (all of it hangs on CF) ...
(define adc-src "
.function f export (
  in: q.a, q.b, q.c
  out: q.r
)
  add q.a, q.b
  adc q.c, 0
  adc q.r, 0
  mov q.t, 7
  ret
.end")
(let ([after (with-model (lambda () (scheduled adc-src)))])
  (check-true (< (position after "add q.a, q.b") (position after "adc q.c, 0")))
  (check-true (< (position after "adc q.c, 0") (position after "adc q.r, 0"))))

;; ... while adcx (CF only) and adox (OF only) are two chains that may interleave: the second
;; adox does not have to wait for the first adcx
(define adx-src "
.function f export (
  in: q.a, q.b, q.c, q.d
  out: q.r
)
  adcx q.a, q.b
  adox q.c, q.d
  adcx q.a, q.c
  adox q.c, q.b
  mov q.r, q.a
  ret
.end")
(let ([nodes (with-model (lambda () (region-nodes (filter instr? (fn-body (fn-of adx-src))) cfg)))])
  (define (flags-of i) (list (snode-flag-uses (vector-ref nodes i)) (snode-flag-defs (vector-ref nodes i))))
  (check-equal? (flags-of 0) '((cf) (cf)) "adcx reads and writes CF only")
  (check-equal? (flags-of 1) '((of) (of)) "adox reads and writes OF only"))

;; ---------------------------------------------------------------- 5. memory
;; two frame slots that do not overlap are independent; a store and a load of the same slot are not
(let ()
  (define (descr src)
    (define nodes (with-model (lambda () (region-nodes (filter instr? (fn-body (fn-of src))) cfg))))
    (for/list ([i (in-range (vector-length nodes))]) (snode-addrs (vector-ref nodes i))))
  (define d (descr "
.function f export (
  in: q.a
  out: q.r
)
  .frame 64
  mov qword ptr [rsp + 0], q.a
  mov q.r, qword ptr [rsp + 32]
  mov q.t, qword ptr [rsp + 0]
  ret
.end"))
  (check-equal? (length d) 4)
  (check-false (may-alias? (car (first d)) (car (second d)) #t) "[rsp+0] and [rsp+32] do not alias")
  (check-true (may-alias? (car (first d)) (car (third d)) #t) "[rsp+0] and [rsp+0] alias")
  (check-true (may-alias? (car (first d)) (car (second d)) #f) "with disambiguation off everything aliases"))

;; widths count: a 64-byte store at [rsp+0] covers [rsp+32] but not [rsp+64]
(let ()
  (define d (for/list ([x (in-vector (let ([f (fn-of "
.function f export (
  in: q.p
  out: q.r
)
  .simd avx512
  .frame 192
  vmovdqu64 zmmword ptr [rsp + 0], zmm.a
  vmovdqu64 zmm.b, zmmword ptr [rsp + 32]
  vmovdqu64 zmm.c, zmmword ptr [rsp + 64]
  mov q.r, 0
  ret
.end")])
                              (with-model (lambda () (region-nodes (filter instr? (fn-body f)) cfg)))))])
              (snode-addrs x)))
  (check-true (may-alias? (car (first d)) (car (second d)) #t) "a 64-byte store at +0 covers +32")
  (check-false (may-alias? (car (first d)) (car (third d)) #t) "+0 and +64 are disjoint at 64 bytes"))

;; a store is never moved past a load that may alias it
(define mem-src "
.function f export (
  in: q.p, q.a
  out: q.r
)
  mov qword ptr [q.p + 0], q.a
  mov q.r, qword ptr [q.p + 0]
  add q.r, 1
  ret
.end")
(let ([after (with-model (lambda () (scheduled mem-src)))])
  (check-true (< (position after "mov qword ptr [q.p + 0], q.a")
                 (position after "mov q.r, qword ptr [q.p + 0]"))
              "a load that may alias a store stays after it"))

;; ---------------------------------------------------------------- 6. barriers
(define branch-src "
.function f export (
  in: q.a, q.b
  out: q.r
)
  mov q.r, q.a
  cmp q.a, q.b
  jb skip
  add q.r, 1
  xor q.t, q.t
skip:
  add q.r, q.b
  ret
.end")
(let ([after (with-model (lambda () (scheduled branch-src)))])
  (check-equal? (position after "jb skip") 2 "the comparison and the branch stay where they are")
  (check-true (< (position after "jb skip") (position after "add q.r, 1")))
  (check-true (< (position after "xor q.t, q.t") (position after "skip:")))
  (check-true (< (position after "skip:") (position after "add q.r, q.b"))))

;; a call is a barrier as well: nothing moves across it
(define call-src "
.function g (
  in: q.x
  out: q.y
)
  mov q.y, q.x
  ret
.end
.function f export (
  in: q.a
  out: q.r
)
  .save all
  mov q.t, q.a
  .call g(q.t)
  mov q.r, rax
  add q.r, 1
  ret
.end")
(let* ([items (parse-string call-src 'test)]
       [f (findf (lambda (x) (and (fn? x) (eq? (fn-name x) 'f))) items)]
       [after (body-text (with-model (lambda () (schedule-fn f cfg the-model))))])
  (check-true (< (position after "mov q.t, q.a") (position after ".call g(q.t)")))
  (check-true (< (position after ".call g(q.t)") (position after "mov q.r, rax"))))

;; ---------------------------------------------------------------- 7. the scheduler does reorder
;; An independent long-latency operation is pulled into the shadow of the critical chain: the
;; second multiply chain starts before the first chain's dependent add.
(define ilp-src "
.function f export (
  in: q.a, q.b, q.c, q.d
  out: q.r
)
  imul q.a, q.b
  add q.a, 1
  imul q.c, q.d
  add q.c, 1
  mov q.r, q.a
  add q.r, q.c
  ret
.end")
(let ([after (with-model (lambda () (scheduled ilp-src)))])
  (check-true (< (position after "imul q.c, q.d") (position after "add q.a, 1"))
              "the independent multiply is issued in the first multiply's latency shadow"))

;; ---------------------------------------------------------------- 8. determinism and identity
(let ([a (with-model (lambda () (scheduled ilp-src)))]
      [b (with-model (lambda () (scheduled ilp-src)))])
  (check-equal? a b "the same input gives the same output"))
(let ([identity-cfg (struct-copy x86-schedule-config cfg [identity? #t])])
  (check-equal? (with-model (lambda () (scheduled ilp-src identity-cfg)))
                (original ilp-src)
                "identity? leaves the order alone"))

;; a straight dependency chain has no freedom: the output is the input
(define serial-src "
.function f export (
  in: q.a
  out: q.r
)
  mov q.r, q.a
  add q.r, 1
  imul q.r, q.r
  add q.r, 3
  ret
.end")
(check-equal? (with-model (lambda () (scheduled serial-src))) (original serial-src)
              "a serial chain comes out unchanged")

;; ---------------------------------------------------------------- 9. the ports of the model
;; a memory access that the model does not place by mnemonic goes to the load or store port
(let ()
  (define nodes (with-model (lambda () (region-nodes (filter instr? (fn-body (fn-of mem-src))) cfg))))
  (check-equal? (snode-port (vector-ref nodes 0)) 'st "mov [mem], reg is a store")
  (check-equal? (snode-port (vector-ref nodes 1)) 'ld "mov reg, [mem] is a load")
  (check-equal? (snode-port (vector-ref nodes 2)) 'int "add reg, imm stays on the integer port")
  (check-equal? (snode-latency (vector-ref nodes 1)) 5 "a load's latency is mov + *load*"))


;; ---------------------------------------------------------------- 10. what the table says only
;; by an implicit operand (the review of 2026-12-25)
;; push and pop write rsp as a suppressed operand and touch a stack slot with no address written
;; down: nothing can be ordered against them, so they are barriers. Before this they looked like
;; two independent instructions and the scheduler swapped them, which swaps what the pops get.
(define push-src "
.function f export (
  in: q.a, q.p
  out: q.x
)
  push q.a
  push qword ptr [q.p]
  pop q.x
  pop q.c
  sub q.x, q.c
  ret
.end")
(check-equal? (with-model (lambda () (scheduled push-src))) (original push-src)
              "push and pop are barriers, so two pushes keep their order")
(check-true (barrier-stmt? (car (filter instr? (fn-body (fn-of push-src)))))
            "push is a barrier (it writes rsp, which has no allocation key)")

;; lea computes an address and touches no memory: the table's role for its operand is AGEN, not
;; MEM. Before this it counted as a load - latency 1 + 4, the load port, and an address
;; descriptor that aliases every store.
(define lea-src "
.function f export (
  in: q.p
  out: q.x
)
  lea q.x, [q.p + 8]
  lea q.y, [q.p + q.x*2 + 16]
  add q.x, q.y
  ret
.end")
(let ([nodes (with-model (lambda () (region-nodes (filter instr? (fn-body (fn-of lea-src))) cfg)))])
  (for ([i (in-range 2)])
    (define nd (vector-ref nodes i))
    (check-false (snode-reads-mem? nd) "lea reads no memory")
    (check-false (snode-writes-mem? nd) "lea writes no memory")
    (check-equal? (snode-addrs nd) '() "lea has no memory access to compare")
    (check-equal? (snode-latency nd) 1 "lea costs the model's 1 cycle, not 1 + *load*")
    (check-equal? (snode-port nd) 'int "lea is not a load")))

;; a suppressed memory operand (stos writes [rdi]) is an access with no address: it aliases
;; everything, so it orders against an explicit access
(define stos-src "
.function f export (
  in: q.p
  out: q.x
)
  mov rdi, q.p
  mov rax, 0
  stosq
  mov q.x, qword ptr [q.p]
  ret
.end")
(let ([nodes (with-model (lambda () (region-nodes (filter instr? (fn-body (fn-of stos-src))) cfg)))])
  (define nd (vector-ref nodes 2))
  (check-true (snode-writes-mem? nd) "stosq writes memory")
  (check-equal? (snode-addrs nd) '(#f) "the stack-less access has no descriptor")
  (check-true (may-alias? #f (car (snode-addrs (vector-ref nodes 3))) #t)
              "an access with no descriptor aliases every other one"))
(let ([after (with-model (lambda () (scheduled stos-src)))])
  (check-true (< (position after "stosq") (position after "mov q.x, qword ptr [q.p]"))
              "a load that may alias the implicit store stays after it"))

;; vzeroupper changes the upper half of every vector register with no operand to show for it
;; (hand-modelled-state-instruction?): it is a barrier, or the allocator has to spill every live
;; vector value around wherever the scheduler put it
(define vzu-src "
.function f export (
  in: q.p
)
  .simd avx2
  vmovdqu ymm.a, [q.p]
  vpaddd ymm.b, ymm.a, ymm.a
  vmovdqu [q.p + 32], ymm.b
  vzeroupper
  vmovdqu ymm.c, [q.p + 64]
  vpaddd ymm.d, ymm.c, ymm.c
  vmovdqu [q.p + 96], ymm.d
  ret
.end")
(check-equal? (with-model (lambda () (scheduled vzu-src))) (original vzu-src)
              "vzeroupper is a barrier, so nothing crosses it")
(check-true (barrier-stmt? (list-ref (filter instr? (fn-body (fn-of vzu-src))) 3))
            "vzeroupper is a barrier")

;; ---------------------------------------------------------------- 11. the names of --sched-only
;; the flag and the environment variable go through one check, so an empty name is the same
;; configuration error either way
(let ()
  (define (names text setting)
    (with-handlers ([exn:fail:rktasm:config?
                     (lambda (e) (map config-problem->string (exn:fail:rktasm:config-problems e)))])
      (collect-problems (lambda (problem!) (x86-schedule-names text setting problem!)))))
  (check-equal? (names "f1,f2" "--sched-only") '(f1 f2))
  (check-equal? (names #f "--sched-only") '())
  (check-equal? (names "probe," "--sched-only")
                '("--sched-only=probe,: 应为逗号分隔的函数名, 不含空名"))
  (check-equal? (names "probe,,x" "ASMP_SCHED_ONLY")
                '("ASMP_SCHED_ONLY=probe,,x: 应为逗号分隔的函数名, 不含空名")))

;; ---------------------------------------------------------------- 12. the barrier rule is
;; default deny (the re-check of 2026-12-25, which found the third instruction in a row whose
;; effect the model cannot express and which was being reordered anyway)
;;
;; What is asserted here is not "these names are barriers" - that would be the list the rule
;; replaced - but that the rule refuses each of them for a reason read off the table, and that
;; ordinary instructions are still moved. The reason is checked too: a case that starts being
;; refused for the wrong reason is a case the rule no longer covers.
(define (one-instruction text #:simd [simd #f])
  (define src (format ".function f export (\n  in: q.p, q.a\n  out: q.x\n)\n~a  ~a\n  ret\n.end"
                      (if simd (format "  .simd ~a\n" simd) "") text))
  (car (filter instr? (fn-body (fn-of src)))))
(define (reasons-of text #:simd [simd #f])
  (define r (barrier-reasons (one-instruction text #:simd simd)))
  (and r (map car r)))
(let ()
  ;; the three fences: their entry lists no operand and no flag at all, which is what the rule
  ;; reads. Before this they looked like instructions that do nothing and were moved freely.
  (for ([mn '("mfence" "lfence" "sfence")])
    (check-equal? (reasons-of mn) '((no-visible-effect))
                  (format "~a is refused because its entry lists no effect" mn)))
  ;; and so is anything else whose entry is empty
  (check-equal? (reasons-of "pause") '((no-visible-effect)))
  (check-equal? (reasons-of "ud2") '((no-visible-effect)))
  ;; push and pop: the stack pointer has no allocation key
  (check-equal? (reasons-of "push q.a") '((unkeyed-write stackpush) (unkeyed-read stackpush)))
  (check-equal? (reasons-of "pop q.x") '((unkeyed-write stackpop) (unkeyed-read stackpop)))
  ;; vzeroupper and vzeroall: the table's own xmm_state_w attribute, not a name in this file
  (check-equal? (reasons-of "vzeroupper" #:simd 'avx2)
                '((attribute xmm_state_w) (no-visible-effect)))
  (check-equal? (reasons-of "vzeroall" #:simd 'avx2)
                '((attribute xmm_state_w) (no-visible-effect)))
  ;; the string instructions: a suppressed segment-register operand, which has no field
  (for ([mn '("stosq" "lodsq" "scasq")])
    (check-equal? (reasons-of mn) '((operand-role SEG0 suppressed)) mn))
  (check-equal? (reasons-of "movsq") '((operand-role SEG0 suppressed) (operand-role SEG1 suppressed)))
  ;; a read-modify-write that carries a lock. `lock` itself cannot be written in this DSL, so the
  ;; two that reach here are xchg with a memory operand (locked whether or not the prefix is
  ;; written: XED marks it LOCKED) and the APX atomics (ATOMIC).
  (check-equal? (reasons-of "xchg q.a, qword ptr [q.p]") '((attribute LOCKED)))
  (check-equal? (reasons-of "aadd dword ptr [q.p], eax") '((attribute ATOMIC)))
  ;; xchg of two registers carries no lock and is not refused
  (check-false (reasons-of "xchg q.a, q.x"))
  ;; state with no allocation key, read as well as written
  (check-equal? (reasons-of "rdtsc") '((category SYSTEM) (unkeyed-read tsc)))
  (check-equal? (reasons-of "stmxcsr dword ptr [q.p]") '((unkeyed-read mxcsr)))
  (check-equal? (reasons-of "ldmxcsr dword ptr [q.p]") '((unkeyed-write mxcsr)))
  ;; a category whose members' effect the operand list does not describe
  (check-equal? (reasons-of "in al, dx") '((category IO)))
  ;; an address the table says is not generated the ordinary way (every gather and scatter)
  (check-equal? (reasons-of "vpgatherdd ymm.d {k1}, [q.p + ymm.i*4]" #:simd 'avx512)
                '((attribute SPECIAL_AGEN_REQUIRED)))
  ;; a flag the table names but no instruction within the model tests, so no edge can be built
  ;; from it: cli/sti write if, cld/std write df. Work would otherwise move into and out of the
  ;; window cli opens (round 4 of the same shape as the fences).
  (check-equal? (reasons-of "cli") '((unorderable-flag vif) (unorderable-flag if)))
  (check-equal? (reasons-of "sti") '((unorderable-flag vif) (unorderable-flag if)))
  (check-equal? (reasons-of "cld") '((unorderable-flag df)))
  (check-equal? (reasons-of "std") '((unorderable-flag df)))
  ;; the condition codes are orderable, so an instruction that only writes those is not refused
  (check-false (reasons-of "sahf") "sahf writes the condition codes, which are modelled")
  (check-false (reasons-of "rcl q.x, 1") "rcl reads and writes cf, which is modelled")
  ;; the two exceptions that have to be named, and the one in the other direction
  (check-equal? (reasons-of "cpuid") '((beyond-model cpuid)))
  (check-equal? (reasons-of "clflush byte ptr [q.p]") '((beyond-model clflush)))
  (check-equal? (reasons-of "bts qword ptr [q.p], q.a") '((bit-offset bts)))
  (check-false (reasons-of "bts qword ptr [q.p], 3") "an immediate bit offset stays in the operand")
  (check-false (reasons-of "bts q.x, q.a") "with no memory operand there is no access")
  (check-false (reasons-of "nop") "the one instruction whose whole effect really is nothing")
  ;; and the instructions the kernels are made of are still moved
  (for ([text '("add q.x, q.a" "mov q.x, qword ptr [q.p]" "mov qword ptr [q.p], q.a"
                "lea q.x, [q.p + 8]" "mov q.x, qword ptr [rsp + 8]" "adcx q.x, q.a"
                "adox q.x, q.a" "imul q.x, q.a" "prefetcht0 byte ptr [q.p]")])
    (check-false (reasons-of text) (format "~a is not a barrier" text))))
;; a fence orders the accesses on either side of it: with nothing in between, the two independent
;; accesses are reordered, so the pair is a control for the fence cases.
;; cli/sti/cld/std are asserted the same way, and not by their reasons alone: they are the fourth
;; instance of this family (round 4), and the defect it fixed was exactly a load moving from after
;; sti to before cli. The reason checks above say the rule refuses them; these say the refusal
;; really keeps a store and a load of another address on their own sides.
(let ()
  (define (two-accesses mid)
    (format ".function f export (\n  in: q.p, q.a\n  out: q.x\n)\n  mov qword ptr [q.p], q.a\n~a  mov q.x, qword ptr [q.p + 64]\n  ret\n.end"
            (if mid (format "  ~a\n" mid) "")))
  (check-false (equal? (with-model (lambda () (scheduled (two-accesses #f))))
                       (original (two-accesses #f)))
               "with nothing in between the load is hoisted over the store it cannot alias")
  (for ([mid '("mfence" "lfence" "sfence" "cpuid" "cli" "sti" "cld" "std")])
    (check-equal? (with-model (lambda () (scheduled (two-accesses mid))))
                  (original (two-accesses mid))
                  (format "nothing crosses ~a" mid))))
;; an unlocked read-modify-write of memory is not refused: it reads and writes memory, so the
;; memory edges order it against every access that may alias
(let ()
  (define src "
.function f export (
  in: q.p, q.a
  out: q.x
)
  xadd qword ptr [q.p], q.a
  mov q.x, qword ptr [q.p]
  ret
.end")
  (check-false (barrier-reasons (car (filter instr? (fn-body (fn-of src))))))
  (check-equal? (with-model (lambda () (scheduled src))) (original src)
                "a load of the address xadd wrote stays after it"))

(printf "sched-tests: ~a\n" (if (zero? failures) "all checks passed" (format "~a failure(s)" failures)))
(exit (if (zero? failures) 0 1))
