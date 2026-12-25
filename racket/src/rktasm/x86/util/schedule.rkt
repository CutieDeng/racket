#lang racket/base

;; ============================================================
;; x86/util/schedule.rkt - operation-level list scheduling for the x86-64 kernel DSL
;; ============================================================
;;
;; Reorders the instructions of one function inside each schedulable region, keeping every
;; dependency, so that independent long-latency work sits in the shadow of the critical chain.
;; The microarchitecture it schedules for is a data file (data/latency-znver5.rktd by default on
;; x86, see driver/wiring-x86.rkt), read through pipeline/util/sched-model.rkt - the same model
;; format and the same loader the AArch64 pipeline uses, which is the only thing the two share
;; (the AArch64 scheduler is pipeline/component/schedule.rkt and stays as it is).
;;
;; Where it runs: after the instructions have been checked against the XED-derived table and
;; before register allocation, on virtual registers, once per input (not once per ABI variant).
;; Every control transfer is a barrier, `call` and `.call` among them, so what a callee clobbers
;; and which calling convention is in force cannot matter to the order this produces.
;;
;; Dependencies (i before j, for i < j in the region):
;;   - registers: RAW / WAR / WAW on the keys of x86/util/regkey.rkt, i.e. on whole registers.
;;     A narrow write (mov al, cl) keeps the bits it does not write, and the specification
;;     table reports it as a read as well (instr-use-def), so it orders like a read-modify-write.
;;   - flags: one pseudo-register per flag (cf of sf zf pf af) from the table's FLAGS row, so
;;     adcx (cf only) and adox (of only) are two independent carry chains, as the hardware has
;;     them, while an adc chain stays in order.
;;   - memory: a store orders against every other access it may alias; two loads never order.
;;     What counts as an access is the table's operand roles (form-memory-accesses), not the
;;     shape of the operand text: lea's address operand is written like a memory operand and
;;     touches nothing, and a suppressed memory operand (stos) touches memory with nothing
;;     written down - it gets no descriptor and so aliases every other access.
;;     Two accesses do not alias when they have the same base key, the same index and scale, a
;;     known width each, and byte ranges that do not overlap; everything else aliases. An
;;     address whose base register is written in between is ordered by the register edges on
;;     that base, so comparing displacements is only ever applied to a base that holds still.
;;
;; Barriers, which nothing is moved across (they split the body into regions and each is written
;; out where it stood), are decided by default deny rather than by a list of names: an
;; instruction is a barrier unless the table says that every effect it has is one of the three
;; above. x86/util/spec.rkt's form-effects-beyond-model makes that decision from the table and
;; names the effects that have no field here; see `barrier-reasons` below for the two cases this
;; module decides itself (a directive and a repeat prefix). What it refuses, with no mnemonic
;; written down anywhere: every control transfer (`ret` by its XED category; `.call`, which the
;; parser turns into mnemonic `call` with a label operand and the argument registers, by
;; `(no-form)`, since the table has no form for that operand list), labels, cli/sti and cld/std
;; (they write if and df, which no form within the model tests, so no edge could order them),
;; mfence/lfence/sfence and every other entry that lists no effect at
;; all, push/pop/leave/enter and anything else that writes a register with no allocation key -
;; rsp above all, since the frame moves under every [rsp + n] - vzeroupper and vzeroall (the
;; xmm_state_w attribute), xchg with memory and the APX atomics (LOCKED, ATOMIC), the string
;; instructions (a suppressed segment-register operand), rdtsc and stmxcsr (a read of state with
;; no key), the x87 and xsave families, and any instruction whose form the table does not
;; describe or whose operands it cannot resolve.
;;
;; Determinism: ties in the priority function are broken by position in the input, so the same
;; input gives the same output and regenerated .S files stay byte-stable.

(require racket/list racket/match
         "parse.rkt" "spec.rkt" "regkey.rkt"
         "../../pipeline/util/sched-model.rkt"
         "../../system/util/config.rkt")

(provide schedule-fn
         ;; for the tests
         (struct-out snode)
         split-regions
         region-nodes
         schedule-region
         barrier-stmt?
         barrier-reasons
         node-latency
         node-port
         may-alias?
         mem-descriptor)

;; one schedulable item: the instruction, its position in the region, what it reads and writes
(struct snode (stmt index uses defs flag-uses flag-defs reads-mem? writes-mem? addrs latency port)
  #:transparent)

;; ---------------------------------------------------------------- barriers
;;
;; Default deny, and by construction rather than by a list of names: an instruction is a barrier
;; unless every effect the specification table lists for it is one this module has a field for -
;; a register with an allocation key, one of the table's flags, or a memory access. The decision
;; itself is x86/util/spec.rkt's form-effects-beyond-model, which reads the table (attributes,
;; operand roles and actions, suppressed operands, the FLAGS row, the category) and returns the
;; effects that have no field. Nothing here names mfence, push, vzeroupper or xchg.
;; Two things are decided here, because they are not effects of the instruction but of this
;; module's own shape: a directive, which carries no operands to reason about, and a repeat
;; prefix, which the parser folds into the mnemonic (rep_movsb) so no form matches it alone.
;; A function call written as `.call` is NOT one of them: the parser turns it into mnemonic
;; `call` with a label operand and the argument registers, the table has no form for that operand
;; list, and form-effects-beyond-model refuses it as `(no-form)`.

;; the allocation-key test form-effects-beyond-model asks with (x86/util/regkey.rkt)
(define (operand-has-key? u) (and (operand-key u) #t))

;; -> #f for an instruction whose every effect the model covers, else the reasons it does not,
;; as (listof (cons reason explanation)) - data for ASMP_SCHED_DEBUG and for the tests.
(define (barrier-reasons x)
  (cond
    [(label? x) (list (cons '(label) "a label: control can arrive here from elsewhere"))]
    [(not (instr? x)) (list (cons '(not-an-instruction) "neither an instruction nor a label"))]
    [else
     (define mn (instr-mnemonic x))
     (define ops (instr-ops x))
     (cond
       [(eq? mn '.directive) (list (cons '(directive) "a directive is written out where it stands"))]
       [(regexp-match? #rx"^rep" (symbol->string mn))
        (list (cons (list 'repeat-prefix mn)
                    "a repeat prefix folded into the mnemonic by the parser: no form matches it"))]
       [else
        ;; Asking the table can itself fail (an implicit operand whose lookup name or whose
        ;; action x86/util/spec.rkt does not model). That is a question with no answer, so it is
        ;; a barrier - never a pass.
        (define reasons
          (with-handlers ([exn:fail? (lambda (e) (list (cons '(table-error) (exn-message e))))])
            (form-effects-beyond-model mn (spec-category mn) (match-form mn ops) ops
                                       operand-has-key?)))
        (and (pair? reasons) reasons)])]))

;; An item that is written out where it stands.
(define (barrier-stmt? x) (and (barrier-reasons x) #t))

;; the body as a list of (barrier . item) and (sched . (listof item))
(define (split-regions items)
  (let loop ([xs items] [run '()])
    (define (flush) (if (null? run) '() (list (cons 'sched (reverse run)))))
    (cond
      [(null? xs) (flush)]
      [(barrier-stmt? (car xs))
       (append (flush) (list (cons 'barrier (car xs))) (loop (cdr xs) '()))]
      [else (loop (cdr xs) (cons (car xs) run))])))

;; ---------------------------------------------------------------- what an instruction touches

;; (list base-key index-key scale disp sym bytes), or #f when the address cannot be compared
(define (mem-descriptor u bytes)
  (match u
    [(list 'mem base index scale disp sym size decor)
     (define bk (if base (operand-key base) 'none))
     (define ik (if index (operand-key index) 'none))
     ;; a base or index with no key is rsp or rip: rsp writes are barriers and rip-relative
     ;; addresses are fixed, so both compare by name
     (define bk* (or bk (and base (match base [(list* 'reg n _) n] [_ #f]))))
     (define ik* (or ik (and index (match index [(list* 'reg n _) n] [_ #f]))))
     (and bk* ik* bytes (list bk* ik* scale disp sym bytes))]
    [_ #f]))

;; may two accesses touch the same byte?
(define (may-alias? a b disambiguate?)
  (cond
    [(not disambiguate?) #t]
    [(or (not a) (not b)) #t]
    [else
     (match-define (list ba ia sa da ma na) a)
     (match-define (list bb ib sb db mb nb) b)
     (cond
       [(not (and (eq? ba bb) (eq? ia ib) (= sa sb) (equal? ma mb))) #t]
       [else (not (or (<= (+ da na) db) (<= (+ db nb) da)))])]))

;; uses/defs of one instruction, split into register keys, flags and memory.
;; What it touches in memory comes from the table's operand roles (form-memory-accesses of
;; x86/util/spec.rkt), not from the shape of the operand text: `lea rax, [rsi + 8]` writes an
;; address into a register and touches no memory, while `stosq` writes memory with no operand to
;; show for it. An access whose position the table gives gets a descriptor (base, index, scale,
;; displacement, width); a suppressed one gets #f, which may-alias? reads as "aliases everything".
(define (instruction-facts x)
  (define mn (instr-mnemonic x))
  (define ops (instr-ops x))
  (define f (match-form mn ops))
  (define-values (uses defs fr fw) (instr-use-def f ops))
  (define (keys l) (remove-duplicates (filter values (map operand-key l))))
  (define accesses (form-memory-accesses f))
  (define addrs
    (for/list ([a accesses])
      (and (car a)
           (mem-descriptor (list-ref ops (car a))
                           (memory-operand-bytes mn f ops (car a))))))
  (values (keys uses) (keys defs) fr fw
          (for/or ([a accesses]) (memory-action-reads? (cdr a)))
          (for/or ([a accesses]) (memory-action-writes? (cdr a)))
          addrs))

;; latency of one instruction under the model: the model's entry for the mnemonic, plus the
;; entry for the pseudo-mnemonic of a memory read (load-latency-mnemonic of the section config,
;; `*load*` by default and listed in the model file) when the instruction reads memory, since
;; the load is part of the same operation on this target (load-op is one macro-op).
(define (node-latency mn reads-mem? load-mnemonic)
  (define m (current-sched-model))
  (+ (model-latency m mn)
     (if (and reads-mem? load-mnemonic) (model-latency m load-mnemonic) 0)))

;; Port of one instruction: the model's entry for the mnemonic. A mnemonic the model does not
;; place and that touches memory goes to the load or the store port instead (load-port and
;; store-port of the section config, `ld` and `st` by default): `mov` is both a register move,
;; a load and a store, so a model that keys ports by mnemonic alone cannot tell them apart,
;; and the measured ceilings differ (6 register moves, 4 loads, 2 stores per cycle).
(define (node-port mn reads-mem? writes-mem? cfg)
  (define m (current-sched-model))
  (define p (model-port m mn))
  (define placed? (not (eq? p (sched-model-default-port m))))
  (cond
    [placed? p]
    [(and writes-mem? (x86-schedule-config-store-port cfg)) => values]
    [(and reads-mem? (x86-schedule-config-load-port cfg)) => values]
    [else p]))

(define (region-nodes items cfg)
  (define load-mnemonic (x86-schedule-config-load-latency-mnemonic cfg))
  (for/vector ([x items] [i (in-naturals)])
    (define-values (uses defs fr fw rm? wm? addrs) (instruction-facts x))
    (snode x i uses defs fr fw rm? wm? addrs
           (node-latency (instr-mnemonic x) rm? load-mnemonic)
           (node-port (instr-mnemonic x) rm? wm? cfg))))

;; ---------------------------------------------------------------- the dependence graph

;; -> (values succs preds), vectors of index lists
(define (build-region-dag nodes disambiguate?)
  (define n (vector-length nodes))
  (define succs (make-vector n '()))
  (define preds (make-vector n '()))
  (define (edge! i j)
    (unless (memv j (vector-ref succs i))
      (vector-set! succs i (cons j (vector-ref succs i)))
      (vector-set! preds j (cons i (vector-ref preds j)))))
  (for* ([j (in-range n)] [i (in-range j)])
    (define a (vector-ref nodes i))
    (define b (vector-ref nodes j))
    (define (touch? la lb) (for/or ([x la]) (and (memq x lb) #t)))
    (when (or
           ;; registers
           (touch? (snode-defs a) (snode-uses b))     ; RAW
           (touch? (snode-uses a) (snode-defs b))     ; WAR
           (touch? (snode-defs a) (snode-defs b))     ; WAW
           ;; memory: only when at least one of them stores
           (and (or (snode-writes-mem? a) (snode-writes-mem? b))
                (or (snode-reads-mem? a) (snode-writes-mem? a))
                (or (snode-reads-mem? b) (snode-writes-mem? b))
                (for*/or ([x (snode-addrs a)] [y (snode-addrs b)])
                  (may-alias? x y disambiguate?))))
      (edge! i j)))
  ;; Flags, one flag at a time and by liveness. Nearly every x86 ALU instruction writes all six
  ;; flags and nearly nothing reads them, so ordering two writes against each other (WAW) would
  ;; serialize a whole kernel. What has to hold is: a read sees the write that reaches it, and
  ;; no write slips between that pair. So, per flag:
  ;;   - the nearest write before a read -> that read;
  ;;   - a read -> every write after it;
  ;;   - every earlier write -> a live write, a live write being one whose value some read in the
  ;;     region sees, plus the last write of the flag in the region, which is taken as read by
  ;;     whatever follows the region (the next barrier may be a jcc; the region never contains it).
  ;; Two writes nobody reads are left unordered: that is what lets an adcx chain (CF) and an adox
  ;; chain (OF) interleave, while an adc chain, whose every link reads CF, stays in order.
  (define flags
    (remove-duplicates
     (append* (for/list ([i (in-range n)])
                (append (snode-flag-uses (vector-ref nodes i)) (snode-flag-defs (vector-ref nodes i)))))))
  (for ([f flags])
    (define ws (for/list ([i (in-range n)] #:when (memq f (snode-flag-defs (vector-ref nodes i)))) i))
    (define rs (for/list ([i (in-range n)] #:when (memq f (snode-flag-uses (vector-ref nodes i)))) i))
    (for ([r rs])
      (define reaching (for/fold ([best #f]) ([w ws] #:when (< w r)) (if (or (not best) (> w best)) w best)))
      (when reaching (edge! reaching r))
      (for ([w ws] #:when (> w r)) (edge! r w)))
    (define last-write (and (pair? ws) (last ws)))
    (for ([w ws])
      (define live?
        (or (eqv? w last-write)
            (for/or ([r rs])
              (and (> r w) (not (for/or ([w2 ws]) (and (> w2 w) (< w2 r))))))))
      (when live?
        (for ([w2 ws] #:when (< w2 w)) (edge! w2 w)))))
  (for ([i (in-range n)])
    (vector-set! succs i (sort (vector-ref succs i) <))
    (vector-set! preds i (sort (vector-ref preds i) <)))
  (values succs preds))

;; height of each node in the dependence graph, in cycles (latency of the longest path from it)
(define (critical-path-heights nodes succs)
  (define n (vector-length nodes))
  (define h (make-vector n 0))
  (for ([i (in-range (sub1 n) -1 -1)])
    (vector-set! h i
                 (+ (snode-latency (vector-ref nodes i))
                    (for/fold ([m 0]) ([s (vector-ref succs i)]) (max m (vector-ref h s))))))
  h)

;; ---------------------------------------------------------------- list scheduling

;; key -> register class for every virtual register the region mentions. Physical registers are
;; left out: the allocator cannot move them, so they are not part of the pressure the scheduler
;; steers, and a key with no class is not counted as live.
(define (region-key-classes nodes)
  (define h (make-hasheq))
  (for* ([i (in-range (vector-length nodes))]
         [u (in-list (instr-ops (snode-stmt (vector-ref nodes i))))])
    (let walk ([u u])
      (match u
        [(list* 'vreg cls name _) (hash-set! h (vreg-key name) (vreg-class cls))]
        [(list 'mem base index _ _ _ _ _) (when base (walk base)) (when index (walk index))]
        [_ (void)])))
  h)

;; the lexicographically smallest candidate by the list the key function gives
(define (argmin-lex candidates key)
  (define (less? a b)
    (cond [(null? a) #f]
          [(< (car a) (car b)) #t]
          [(> (car a) (car b)) #f]
          [else (less? (cdr a) (cdr b))]))
  (for/fold ([best #f] [best-key #f] #:result best) ([c candidates])
    (define k (key c))
    (if (or (not best) (less? k best-key)) (values c k) (values best best-key))))

;; -> list of indices, a topological order of the region
(define (schedule-region nodes cfg)
  (define n (vector-length nodes))
  (cond
    [(<= n 1) (for/list ([i (in-range n)]) i)]
    [(x86-schedule-config-identity? cfg) (for/list ([i (in-range n)]) i)]
    [else
     (define-values (succs preds)
       (build-region-dag nodes (x86-schedule-config-mem-disambiguation? cfg)))
     (define cp (critical-path-heights nodes succs))
     (define pred-count (build-vector n (lambda (i) (length (vector-ref preds i)))))
     (define scheduled (make-vector n #f))
     (define finish (make-vector n 0))
     (define classes (region-key-classes nodes))   ; key -> register class
     (define (class-of k) (hash-ref classes k #f))
     ;; how many uses of each key are still ahead
     (define remaining (make-hash))
     (for* ([i (in-range n)] [u (snode-uses (vector-ref nodes i))])
       (when (class-of u) (hash-update! remaining u add1 0)))
     (define live (make-hash))
     (define (live-count cls) (for/sum ([(k v) live]) (if (eq? (class-of k) cls) 1 0)))
     (define limits (x86-schedule-config-pressure-limits cfg))
     (define (over-pressure?)
       (for/or ([l limits]) (> (live-count (car l)) (cdr l))))
     (define (delta-live nd)
       (+ (for/sum ([w (snode-defs nd)])
            (if (and (class-of w) (not (hash-ref live w #f)) (> (hash-ref remaining w 0) 0)) 1 0))
          (- (for/sum ([u (snode-uses nd)])
               (if (and (class-of u) (= (hash-ref remaining u 0) 1) (hash-ref live u #f)) 1 0)))))
     (define issue-width
       (or (x86-schedule-config-issue-width cfg)
           (sched-model-issue-width (current-sched-model))))
     (define ports? (x86-schedule-config-ports? cfg))
     (define port-used (make-hash))
     (define (port-of i) (snode-port (vector-ref nodes i)))
     (define (port-free? i)
       (or (not ports?)
           (< (hash-ref port-used (port-of i) 0)
              (model-port-capacity (current-sched-model) (port-of i)))))
     (define result '())
     (define (issue! i cycle)
       (set! result (cons i result))
       (vector-set! scheduled i #t)
       (vector-set! finish i (+ cycle (snode-latency (vector-ref nodes i))))
       (define nd (vector-ref nodes i))
       (for ([u (snode-uses nd)] #:when (class-of u))
         (hash-update! remaining u sub1 0)
         (when (= (hash-ref remaining u 0) 0) (hash-remove! live u)))
       (for ([w (snode-defs nd)] #:when (and (class-of w) (> (hash-ref remaining w 0) 0)))
         (hash-set! live w #t))
       (for ([s (vector-ref succs i)])
         (vector-set! pred-count s (sub1 (vector-ref pred-count s)))))
     (define (ready-cycle i)
       (for/fold ([c 0]) ([p (vector-ref preds i)]) (max c (vector-ref finish p))))
     (define maxdist (x86-schedule-config-max-distance cfg))
     (let loop ([cycle 0] [issued 0])
       (define pending
         (for/list ([i (in-range n)]
                    #:when (and (not (vector-ref scheduled i)) (zero? (vector-ref pred-count i))))
           i))
       (unless (null? pending)
         (define out-position (length result))
         (define data-ready (for/list ([i pending] #:when (<= (ready-cycle i) cycle)) i))
         (define within
           (cond
             [(not maxdist) data-ready]
             [else
              (define f (filter (lambda (i) (<= (- (snode-index (vector-ref nodes i)) out-position) maxdist))
                                data-ready))
              (cond [(pair? f) f]
                    [(null? data-ready) '()]
                    [else (list (argmin (lambda (i) (snode-index (vector-ref nodes i))) data-ready))])]))
         (define candidates (filter port-free? within))
         (cond
           [(or (null? candidates) (>= issued issue-width))
            ;; nothing can go out this cycle: move to the earliest cycle that changes that
            (define next (for/fold ([m #f]) ([i pending])
                           (define d (max (add1 cycle) (ready-cycle i)))
                           (if (or (not m) (< d m)) d m)))
            (hash-clear! port-used)
            (loop (or next (add1 cycle)) 0)]
           [else
            ;; cp (the default): the longest remaining dependence path first, so that what the
            ;; rest waits for goes out early; under pressure, what frees the most registers.
            ;; pmin: always pressure first. blend: the same as cp here, kept as its own name
            ;; because the AArch64 scheduler distinguishes them. Ties: position in the input.
            (define (pressure-key i)
              (list (delta-live (vector-ref nodes i)) (- (vector-ref cp i)) i))
            (define (path-key i) (list (- (vector-ref cp i)) i))
            (define pick
              (case (x86-schedule-config-priority cfg)
                [(pmin) (argmin-lex candidates pressure-key)]
                [else (argmin-lex candidates (if (over-pressure?) pressure-key path-key))]))
            (when ports? (hash-update! port-used (port-of pick) add1 0))
            (issue! pick cycle)
            (loop cycle (add1 issued))])))
     (reverse result)]))

;; ---------------------------------------------------------------- the pass

;; fn -> fn with the body of each region reordered. The caller decides whether a function is
;; scheduled at all (driver/x86-as.rkt: the `.sched` directive, --sched, --sched-only) and hands
;; over the microarchitecture model it read (x86/component/schedule.rkt: reading the file is the
;; component's work, this module is pure).
;; `report` is called once per schedulable region with the function's name, the region's size and
;; how many of its instructions ended up in a different position; `report-barrier` once per
;; barrier instruction with the function's name, the instruction and the reasons it is one (the
;; barrier decision is default deny, so being able to read back why one instruction became a
;; barrier is what keeps that reviewable). Both are how the component prints ASMP_SCHED_DEBUG;
;; the defaults report nothing.
(define (schedule-fn f cfg model [report void] [report-barrier void])
  (parameterize ([current-sched-model model])
    (define body
      (append*
       (for/list ([r (split-regions (fn-body f))])
         (case (car r)
           [(barrier)
            (when (instr? (cdr r)) (report-barrier (fn-name f) (cdr r) (barrier-reasons (cdr r))))
            (list (cdr r))]
           [else
            (define nodes (region-nodes (cdr r) cfg))
            (define order (schedule-region nodes cfg))
            (report (fn-name f) (vector-length nodes)
                    (for/sum ([i order] [p (in-naturals)]) (if (= i p) 0 1)))
            (for/list ([i order])
              (snode-stmt (vector-ref nodes i)))]))))
    (define g (fn (fn-name f) (fn-export? f) (fn-ins f) (fn-outs f) (fn-inouts f)
                  body (fn-save f) (fn-line f)))
    (set-fn-simd! g (fn-simd f))         ; #:auto fields are not constructor arguments
    (set-fn-frame! g (fn-frame f))
    (set-fn-spill! g (fn-spill f))
    (set-fn-sched! g (fn-sched f))
    g))

;; ------------------------------------------------------------
;; 接口 (docs/system-design.md §2): x86/component/schedule.rkt 实现, driver/wiring-x86.rkt 装进系统
;; ------------------------------------------------------------
(require "../../system/util/interface.rkt")
(provide (struct-out x86-schedule-impl)
         x86-schedule-function
         x86-schedule-model)
(define-interface x86-schedule
  ;; fn (x86/util/parse.rkt) -> fn, 每个区段的指令重排过
  (x86-schedule-function fn)
  ;; 本节在用的微架构模型 (组件读文件, 只读一次; 读不了时抛 exn:fail:rktasm:config)
  (x86-schedule-model))
