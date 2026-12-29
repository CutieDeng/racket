;; ============================================================
;; reference-unknown.rktd - 两个参考汇编器都不认识的编码 (评审 2 V-11)
;; ============================================================
;;
;; 参考汇编器: clang 21.1.8 (llvm-mc -triple=aarch64 -mattr=+all) 与 GNU as 2.42 (验收规则:
;; 两者都收)。这里列的指令两者都拒, 而 MRS (AARCHMRS 2025-12) 有、llvm 23.1.5 或 GNU as 2.47 收;
;; rktasm 把它们输出成 .inst (--unknown-instructions, 默认 inst)。
;;
;; 每行 (编码名 all) 或 (编码名 (选项名 ...)):
;;   all          这个编码的写法 clang 21 一条都不收 (新指令、新形式)
;;   (选项名 ...) 老编码里只有这些具名选项是新的 (bti r、dc gbva、prfm ir), 其余写法照常输出
;; 来源: LLVM test/MC/AArch64 抽出的 43,062 行 (评审 2 的语料), 逐行交给 rktasm 校验、llvm-mc 21
;; 与 23 (单行单进程, 避免 movprfx 配对串扰); 编码按 rktasm 匹配到的。clang 21 只拒某种写法的
;; (ld64b x2, [x13, #0] 的 #0) 不在表里。MRS/MSR 的新系统寄存器名 rktasm 写成结构式
;; s<op0>_<op1>_c<n>_c<m>_<op2>, 两者都收, 也不在表里。
;; 校验: test/encode-oracle-test.rkt 用 test/fixtures/encode-oracle.tsv 逐行核对判定与编码。
("BTI_HB_hints" ("r"))
("DC" ("gbva" "zgbva"))
("FDOT_asimdelem_FP16FP32" all)
("FDOT_asimdsame2_FP16FP32" all)
("FMMLA_asimd_FP16FP16" all)
("FMMLA_asimd_FP16FP32" all)
("GIC" all)
("GICR" all)
("GSB" all)
("LDAPP_64_ldiappstilp" all)
("LDAP_64_ldiappstilp" all)
("PLBI" all)
("PRFM_P_ldst_pos" ("ir"))
("SETGOEN_memset_go" all)
("SETGOETN_memset_go" all)
("SETGOET_memset_go" all)
("SETGOE_memset_go" all)
("SETGOMN_memset_go" all)
("SETGOMTN_memset_go" all)
("SETGOMT_memset_go" all)
("SETGOM_memset_go" all)
("SETGOPN_memset_go" all)
("SETGOPTN_memset_go" all)
("SETGOPT_memset_go" all)
("SETGOP_memset_go" all)
("SHUH_HI_hints" all)
("STCPH_HI_hints" all)
("STLP_64_ldiappstilp" all)
("TENTER_te_exception" all)
("TEXIT_te_branch_reg" all)
("addqp_z_zz_" all)
("addsubp_z_zz_" all)
("bfmmla_z_zzz_h" all)
("fcvtzsn_z_mz2_" all)
("fcvtzun_z_mz2_" all)
("fmmla_z_zzz_h" all)
("luti6_mz4_ztmz3_1" all)
("luti6_mz4_ztmz3_4" all)
("luti6_z_ztz_" all)
("luti6_z_zzz_16" all)
("luti6_z_zzz_8" all)
("sabal_z_zz_" all)
("scvtf_z_z_" all)
("scvtflt_z_z_" all)
("sdot_z16_zzz_h" all)
("sdot_z16_zzzi_h" all)
("sqrshrn_z_mz2_b" all)
("sqrshrun_z_mz2_b" all)
("sqshrn_z_mz2_" all)
("sqshrun_z_mz2_" all)
("subp_z_p_zz_" all)
("uabal_z_zz_" all)
("ucvtf_z_z_" all)
("ucvtflt_z_z_" all)
("udot_z16_zzz_h" all)
("udot_z16_zzzi_h" all)
("uqrshrn_z_mz2_b" all)
("uqshrn_z_mz2_" all)
