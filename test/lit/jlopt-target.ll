; Like opt, jlopt optimizes for the target of a module that has a triple: the loop
; vectorizer only vectorizes this loop with a target machine's cost model.

; REQUIRES: x86-registered-target

; RUN: opt -passes=loop-vectorize -S %s | FileCheck %s --check-prefix=GENERIC
; RUN: opt -mtriple=x86_64-unknown-linux-gnu -passes=loop-vectorize -S %s | FileCheck %s --check-prefix=X86

; Like opt (LLVM 18 and later), jlopt gives a module without a data layout that of the
; target machine, but only if the module or the command line has a triple. The parser
; already knows it: a load without an alignment gets that of the target's layout.
; RUN: %if llvm-ge-18 %{ opt -mtriple=x86_64-unknown-linux-gnu -passes=verify -S %s | FileCheck %s --check-prefix=LAYOUT %}
; RUN: opt -passes=verify -S %s | FileCheck %s --check-prefix=NOLAYOUT
; LAYOUT: target datalayout = "e-m:e-
; LAYOUT-LABEL: @load(
; LAYOUT: load i64, ptr %p, align 8
; NOLAYOUT-NOT: target datalayout

; GENERIC-NOT: vector.body
; X86: vector.body:
; X86: load <{{[0-9]+}} x i32>

define void @add(ptr noalias %a, ptr noalias %b, i64 %n) {
entry:
  br label %loop

loop:
  %i = phi i64 [ 0, %entry ], [ %i.next, %loop ]
  %pa = getelementptr inbounds i32, ptr %a, i64 %i
  %pb = getelementptr inbounds i32, ptr %b, i64 %i
  %x = load i32, ptr %pa
  %y = load i32, ptr %pb
  %z = add i32 %x, %y
  store i32 %z, ptr %pa
  %i.next = add nuw nsw i64 %i, 1
  %done = icmp eq i64 %i.next, %n
  br i1 %done, label %exit, label %loop

exit:
  ret void
}

define i64 @load(ptr %p) {
  %v = load i64, ptr %p
  ret i64 %v
}
