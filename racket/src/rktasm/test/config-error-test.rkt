#lang racket/base
;; test/config-error-test.rkt — 配置错误 (docs/system-design.md §6)
;;
;; 建配置时 (config-from-environment、options-from-environment、命令行旗标) 查出的不合法值
;; 一次全部报告为 exn:fail:rktasm:config (字段 problems: setting value reason), 外部用
;; with-handlers 可以捕获; require driver/wiring.rkt 不读环境变量, 不因它们失败;
;; 命令行打印「配置错误: <设置>=<值>: <原因>」并以 2 退出 (汇编错误是 1)。

(require rackunit
         racket/file
         racket/set
         racket/string
         racket/system
         racket/runtime-path
         "../driver/wiring.rkt"
         "../system/util/config.rkt"
         (only-in "../assembler/util/options.rkt" as-options-scheduler-all? as-options-scheduler-only
                  default-as-options)
         (only-in "../pipeline/util/sched-model.rkt" sched-model-name))

(define-runtime-path rktasm-root "..")
(define-runtime-path wiring-file "../driver/wiring.rkt")
(define racket-exe (find-system-path 'exec-file))

;; 只含给出变量的环境: (env "ASMP_SCHED_ISSUE" "abc" ...)
(define (env . names+values)
  (apply make-environment-variables (map string->bytes/utf-8 names+values)))

;; thunk 抛出的 exn:fail:rktasm:config, 没抛时 #f
(define (config-error-of thunk)
  (with-handlers ([exn:fail:rktasm:config? values])
    (thunk)
    #f))

(define (config-error/env proc . names+values)
  (config-error-of
   (lambda ()
     (parameterize ([current-environment-variables (apply env names+values)])
       (proc)))))

(define (settings e) (map config-problem-setting (exn:fail:rktasm:config-problems e)))

;; ------------------------------------------------------------
;; config-from-environment / options-from-environment
;; ------------------------------------------------------------

(test-case "a bad ASMP_SCHED_MODEL raises exn:fail:rktasm:config naming the variable, the value and the model file"
  (define e (config-error/env (lambda () (config-from-environment default-config))
                              "ASMP_SCHED_MODEL" "nosuch"))
  (check-pred exn:fail:rktasm:config? e)
  (when e
    (check-pred exn:fail? e)
    (define ps (exn:fail:rktasm:config-problems e))
    (check-equal? (length ps) 1)
    (check-equal? (config-problem-setting (car ps)) "ASMP_SCHED_MODEL")
    (check-equal? (config-problem-value (car ps)) "nosuch")
    (check-regexp-match #rx"model file not found: .*/nosuch[.]rktd$" (config-problem-reason (car ps)))
    (check-equal? (exn-message e) (string-append "配置错误: " (config-problem->string (car ps))))))

(test-case "every bad variable is reported in one exception, one message line each"
  (define e (config-error/env (lambda () (config-from-environment default-config))
                              "ASMP_SCHED_MODEL" "nosuch"
                              "ASMP_SCHED_ISSUE" "abc"
                              "ASMP_CRIT_WEIGHT" "heavy"
                              "ASMP_SCHED_PRIO" "fast"
                              "ASMP_NO_REMAT" "0"
                              "RKTASM_VALIDATOR" "new"))
  (check-pred exn:fail:rktasm:config? e)
  (when e
    (check-equal? (list->set (settings e))
                  (set "ASMP_SCHED_MODEL" "ASMP_SCHED_ISSUE" "ASMP_CRIT_WEIGHT" "ASMP_SCHED_PRIO"
                       "ASMP_NO_REMAT" "RKTASM_VALIDATOR"))
    (check-equal? (length (string-split (exn-message e) "\n")) 6)
    (for ([line (in-list (string-split (exn-message e) "\n"))])
      (check-regexp-match #rx"^配置错误: [A-Z_]+=" line))))

(test-case "ASMP_SCHED_ISSUE that is not a positive integer is a problem, not a fallback to the model's width"
  (for ([bad (in-list '("abc" "0" "2.5"))])
    (define e (config-error/env (lambda () (config-from-environment default-config))
                                "ASMP_SCHED_ISSUE" bad))
    (check-pred exn:fail:rktasm:config? e bad)
    (when e
      (check-equal? (map (lambda (p) (list (config-problem-setting p) (config-problem-value p)))
                         (exn:fail:rktasm:config-problems e))
                    (list (list "ASMP_SCHED_ISSUE" bad))))))

(test-case "valid values keep their meaning (control)"
  (define cfg
    (parameterize ([current-environment-variables
                    (env "ASMP_SCHED_ISSUE" "2" "ASMP_SCHED_PORTS" "0" "ASMP_NO_CLOB" "1"
                         "ASMP_SCHED_PRIO" "pmin" "RKTASM_VALIDATOR" "compare" "ASMP_SCHED_MODEL" "latency"
                         "ASMP_CRIT_WEIGHT" "0.5" "ASMP_SCHED_MAXDIST" "8" "ASMP_SCHED_DEBUG" "1")])
      (config-from-environment default-config)))
  (define sched (system-config-pipeline-schedule cfg))
  (check-equal? (pipeline-schedule-config-issue-width sched) 2)
  (check-false (pipeline-schedule-config-ports? sched))
  (check-equal? (pipeline-schedule-config-priority sched) 'pmin)
  (check-equal? (pipeline-schedule-config-max-distance sched) 8)
  (check-true (pipeline-schedule-config-debug? sched))
  ;; data/latency.rktd 装载出的模型 (名字同内置的 apple-m, 是另一个值)
  (check-equal? (sched-model-name (pipeline-schedule-config-model sched)) 'apple-m)
  (check-not-eq? (pipeline-schedule-config-model sched)
                 (pipeline-schedule-config-model (system-config-pipeline-schedule default-config)))
  (check-false (pipeline-allocator-config-clobber-union? (system-config-pipeline-allocator cfg)))
  (check-equal? (pipeline-allocator-config-criticality-weight (system-config-pipeline-allocator cfg)) 0.5)
  (check-equal? (syntax-validator-config-mode (system-config-syntax-validator cfg)) 'compare)
  ;; 没有变量: 配置不变
  (check-equal? (parameterize ([current-environment-variables (env)])
                  (config-from-environment default-config))
                default-config))

(test-case "options-from-environment reports bad ASMP_SCHED and ASMP_SCHED_ONLY together"
  (define e (config-error/env (lambda () (options-from-environment default-as-options))
                              "ASMP_SCHED" "yes" "ASMP_SCHED_ONLY" "f,,g"))
  (check-pred exn:fail:rktasm:config? e)
  (when e
    (check-equal? (settings e) '("ASMP_SCHED_ONLY" "ASMP_SCHED")))
  ;; 对照: 合法的值
  (define opts (parameterize ([current-environment-variables (env "ASMP_SCHED" "1" "ASMP_SCHED_ONLY" "f,g")])
                 (options-from-environment default-as-options)))
  (check-true (as-options-scheduler-all? opts))
  (check-equal? (as-options-scheduler-only opts) (set 'f 'g)))

;; ------------------------------------------------------------
;; 子进程: require driver/wiring.rkt 与命令行
;; ------------------------------------------------------------

;; 以子进程运行 racket args...; 环境 = 当前环境去掉 ASMP_*、RKTASM_*, 加上 names+values;
;; cwd 为 dir -> (values 退出码 标准输出 标准错误)
(define (run-racket dir names+values . args)
  (define vars (environment-variables-copy (current-environment-variables)))
  (for ([name (in-list (environment-variables-names vars))]
        #:when (regexp-match? #rx#"^(ASMP_|RKTASM_)" name))
    (environment-variables-set! vars name #f))
  (let loop ([kvs names+values])
    (unless (null? kvs)
      (environment-variables-set! vars (string->bytes/utf-8 (car kvs)) (string->bytes/utf-8 (cadr kvs)))
      (loop (cddr kvs))))
  (define out (open-output-string))
  (define err (open-output-string))
  (define code
    (parameterize ([current-environment-variables vars]
                   [current-directory dir]
                   [current-output-port out]
                   [current-error-port err])
      (apply system*/exit-code racket-exe args)))
  (values code (get-output-string out) (get-output-string err)))

(define (lines . xs) (string-append (string-join xs "\n") "\n"))
(define ok-source
  (lines ".text"
         ".asmp.function small abi=aapcs64 export"
         "small:"
         "  add x.t, x0, x1"
         "  eor x0, x.t, x1"
         "  ret"
         ".asmp.end_function"))
(define parse-error-source
  (lines ".text"
         ".asmp.function small abi=aapcs64 export"
         "small:"
         "  add x.t, x0, ["
         "  ret"
         ".asmp.end_function"))
;; cli/as.rkt --gnu-input --apple --allow-sp-writes args... -o out.s in.asm, cwd = rktasm 目录
;; -> (values 退出码 标准输出 标准错误 out.s 是否写出)
(define (run-cli names+values #:source [source ok-source] . args)
  (define dir (make-temporary-file "rktasm-config-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (define in (build-path dir "in.asm"))
     (define out (build-path dir "out.s"))
     (display-to-file source in)
     (define-values (code stdout stderr)
       (apply run-racket rktasm-root names+values "cli/as.rkt" "--gnu-input" "--apple" "--allow-sp-writes"
              (append args (list "-o" (path->string out) (path->string in)))))
     (values code stdout stderr (file-exists? out)))
   (lambda () (delete-directory/files dir))))

(test-case "requiring driver/wiring.rkt with bad variables set does not fail"
  (define-values (code stdout stderr)
    (run-racket rktasm-root '("ASMP_SCHED_MODEL" "nosuch" "ASMP_SCHED_ISSUE" "abc" "ASMP_SCHED" "yes")
                "-l" "racket/base" "-e" (format "(require (file ~s))" (path->string wiring-file))))
  (check-equal? code 0 stderr)
  (check-equal? stderr ""))

(test-case "CLI: a bad variable prints the configuration error and exits 2 before assembling"
  (define-values (code stdout stderr written?) (run-cli '("ASMP_SCHED_MODEL" "nosuch")))
  (check-equal? code 2 stderr)
  (check-regexp-match #rx"^配置错误: ASMP_SCHED_MODEL=nosuch: sched-model: model file not found: [^\n]*/nosuch[.]rktd\n$"
                      stderr)
  (check-equal? stdout "")
  (check-false written?))

(test-case "CLI: bad variables and bad flag values are reported together"
  (define-values (code stdout stderr written?)
    (run-cli '("ASMP_SCHED_ISSUE" "abc" "ASMP_SCHED_PRIO" "fast")
             "--sched-model" "nosuchmodel" "-S" "nosuch" "--max-iters" "many"))
  (check-equal? code 2 stderr)
  (check-equal? (for/list ([line (in-list (string-split stderr "\n"))])
                  (cadr (regexp-match #rx"^配置错误: ([^=]+)=" line)))
                ;; 环境变量在前, 旗标按命令行上的次序
                '("ASMP_SCHED_ISSUE" "ASMP_SCHED_PRIO" "--sched-model" "--stop-after" "--max-iters"))
  (check-false written?))

(test-case "CLI: exit codes 0 (valid configuration), 1 (assembly error), 2 (configuration error) are distinct"
  (define-values (code0 stdout0 stderr0 written0?) (run-cli '("ASMP_SCHED" "1" "ASMP_SCHED_ISSUE" "2")))
  (check-equal? code0 0 stderr0)
  (check-true written0?)
  ;; 汇编错误 (解析错误)
  (define-values (code1 stdout1 stderr1 written1?) (run-cli '() #:source parse-error-source))
  (check-equal? code1 1 stderr1)
  (check-false (regexp-match? #rx"配置错误" stderr1))
  ;; --help 不受环境变量影响
  (define-values (codeh stdouth stderrh)
    (run-racket rktasm-root '("ASMP_SCHED_MODEL" "nosuch") "cli/as.rkt" "--help"))
  (check-equal? codeh 0 stderrh)
  (check-regexp-match #rx"--sched-model" stdouth))
