#lang racket

;; 文档、生成头与帮助文本里的路径和选项要对得上当前的树 (docs/merge-review-2026-11-08.md C10):
;;   - driver/ 下文件里的命令行 "racket <路径>"、"python3 <路径>" 指向存在的文件 (相对 rktasm 目录)
;;   - README.md: 命令行与 example/ 文件存在; 选项表里的长选项 driver/as.rkt 都定义了;
;;     项目结构树的顶层条目与 rktasm 目录下的实际目录一致
;;   - x86/README.md 里的 .rkt 路径存在
;;   - syntax/data/README.md 的目录树列出 syntax/data 下的全部 .rktd, 列出的都存在
;;   - .gitmodules (若有) 的每个 path 都存在

(require rackunit
         racket/runtime-path)

(define-runtime-path ROOT "..")
(define REPO (build-path ROOT 'up 'up 'up))

(define (exists-under? base rel)
  (define p (build-path base rel))
  (or (file-exists? p) (directory-exists? p)))
(define (missing base rels) (remove-duplicates (filter (lambda (r) (not (exists-under? base r))) rels)))
(define (text . ps) (file->string (apply build-path ROOT ps)))

;; racket / python3 / raco make / raco test 之后的 .rkt、.py 路径
(define (command-paths s)
  (regexp-match* #px"(?:racket|python3?|raco (?:make|test)) +([A-Za-z0-9_./-]+\\.(?:rkt|py))" s
                 #:match-select cadr))

;; 目录树块里 "├── x" / "└── x" 行的名字; top? 时只取第 0 列的行 (顶层条目)
(define (tree-names s #:top? top?)
  (regexp-match* (if top? #px"(?m:^[├└]── ([^ /]+))" #px"[├└]── ([^ ]+)") s #:match-select cadr))

(define (real-dirs dir)
  (sort (for/list ([p (directory-list dir)]
                   #:when (directory-exists? (build-path dir p))
                   #:unless (regexp-match? #rx"^[.]|^compiled$" (path->string p)))
          (path->string p))
        string<?))

(test-case "commands printed or documented in driver/ name files that exist"
  (define files
    (for/list ([f (in-directory (build-path ROOT "driver"))]
               #:when (regexp-match? #rx"[.](rkt|py)$" (path->string f)))
      f))
  (for ([f (in-list files)])
    (check-equal? (missing ROOT (command-paths (file->string f))) '() (path->string f))))

(test-case "README.md: commands and example files exist"
  (define s (text "README.md"))
  (check-equal? (missing ROOT (command-paths s)) '())
  ;; 「重复、无读者…」一节列的是不在树里的文件 (如 benchmark 的输入), 不查
  (define usage (car (regexp-split #rx"## 重复、无读者" s)))
  (check-equal? (missing ROOT (regexp-match* #px"example/[A-Za-z0-9_.-]+\\.(?:d|asm)" usage)) '()))

(test-case "README.md: every long option in the option table is defined in driver/as.rkt"
  (define s (text "README.md"))
  (define table (cadr (regexp-match #px"### 命令行选项\n(.*?)\n###" s)))
  (define rows (regexp-match* #px"(?m:^\\|.*$)" table))
  (define options (remove-duplicates (append* (map (lambda (r) (regexp-match* #px"--[a-z][a-z-]*" r)) rows))))
  (define as-src (text "driver" "as.rkt"))
  (check-true (pair? options))
  (check-equal? (filter (lambda (o) (not (string-contains? as-src (format "\"~a\"" o)))) options) '()))

(test-case "README.md: the project tree lists exactly the directories of racket/src/rktasm"
  (define s (text "README.md"))
  (define tree (cadr (regexp-match #px"## 项目结构\n.*?```\n(.*?)```" s)))
  (check-equal? (sort (remove-duplicates (tree-names tree #:top? #t)) string<?) (real-dirs ROOT)))

(test-case "x86/README.md: .rkt paths exist (racket/src/... from the repository root)"
  (define paths (remove-duplicates (regexp-match* #px"[A-Za-z0-9_./-]+\\.rkt(?![a-z])" (text "x86" "README.md"))))
  (define-values (repo-rel root-rel) (partition (lambda (p) (string-prefix? p "racket/src/")) paths))
  (check-true (pair? root-rel))
  (check-equal? (missing ROOT root-rel) '())
  (check-equal? (missing REPO repo-rel) '()))

(test-case "syntax/data/README.md: the directory tree lists every .rktd file and nothing else"
  (define dir (build-path ROOT "syntax" "data"))
  (define listed (filter (lambda (n) (regexp-match? #rx"[.]rktd$" n))
                         (tree-names (text "syntax" "data" "README.md") #:top? #f)))
  (define present
    (for/list ([f (in-directory dir)] #:when (regexp-match? #rx"[.]rktd$" (path->string f)))
      (path->string (file-name-from-path f))))
  (check-equal? (sort listed string<?) (sort present string<?)))

(test-case ".gitmodules: every submodule path exists"
  (define f (build-path ROOT ".gitmodules"))
  (when (file-exists? f)
    (check-equal? (missing ROOT (regexp-match* #px"(?m:^\\s*path = (\\S+))" (file->string f) #:match-select cadr))
                  '())))
