; Like opt (LLVM 18 and later), jlopt gives a module without a data layout that of its
; target machine before parsing and verifying the module (see also jlopt-target.ll).

; REQUIRES: x86-registered-target, llvm-ge-18
; RUN: split-file %s %t

; an empty layout is none, also with a comment after it
; RUN: opt -passes=verify -S %t/empty.ll | FileCheck %t/empty.ll
; RUN: sed 's/^target datalayout = ""$/& ; none/' %t/empty.ll | opt -passes=verify -S | FileCheck %t/empty.ll

; the verifier checks the module with the inferred layout: the mask of `llvm.ptrmask`
; must be as wide as the pointer's index
; RUN: opt -passes=verify -S %t/verify.ll | FileCheck %t/verify.ll

;--- empty.ll
target datalayout = ""
target triple = "x86_64-unknown-linux-gnu"

; CHECK: target datalayout = "e-m:e-
; CHECK: load i64, ptr %p, align 8
define i64 @load(ptr %p) {
  %v = load i64, ptr %p
  ret i64 %v
}

;--- verify.ll
target triple = "i386-unknown-linux-gnu"

; CHECK: call ptr @llvm.ptrmask.p0.i32(ptr %p, i32 -16)
define ptr @mask(ptr %p) {
  %q = call ptr @llvm.ptrmask.p0.i32(ptr %p, i32 -16)
  ret ptr %q
}

declare ptr @llvm.ptrmask.p0.i32(ptr, i32)
