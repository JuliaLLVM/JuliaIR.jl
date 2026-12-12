; LateLowerGCFrame drops the null stores to rooted allocas at the start of the entry block,
; whose frame slots are null already (as from Julia 1.12 on, JuliaLang/julia#55767, which
; the port applies to every version). Like the C++ pass, which matches `MemSetInst`, that
; includes `llvm.memset.inline`.

; RUN: opt -passes='function(LateLowerGCFrame)' -S %s | FileCheck %s

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128-ni:10:11:12:13"
target triple = "x86_64-unknown-linux-gnu"

declare ptr @julia.get_pgcstack()
declare void @jl_safepoint()
declare ptr addrspace(10) @jl_box_int64(i64)
declare void @use(ptr)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
declare void @llvm.memset.inline.p0.i64(ptr, i8, i64, i1)

; CHECK-LABEL: @memset_inline(
; CHECK: %gcframe = call ptr @julia.new_gc_frame(
; CHECK-NOT: @llvm.memset
; CHECK: call void @jl_safepoint()
define void @memset_inline(i64 %x) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %roots = alloca ptr addrspace(10), i32 2, align 8
  call void @llvm.memset.inline.p0.i64(ptr align 8 %roots, i8 0, i64 16, i1 false)
  %v = call ptr addrspace(10) @jl_box_int64(i64 %x)
  call void @jl_safepoint()
  store ptr addrspace(10) %v, ptr %roots
  call void @use(ptr %roots)
  ret void
}

; CHECK-LABEL: @memset(
; CHECK: %gcframe = call ptr @julia.new_gc_frame(
; CHECK-NOT: @llvm.memset
; CHECK: call void @jl_safepoint()
define void @memset(i64 %x) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %roots = alloca ptr addrspace(10), i32 2, align 8
  call void @llvm.memset.p0.i64(ptr align 8 %roots, i8 0, i64 16, i1 false)
  %v = call ptr addrspace(10) @jl_box_int64(i64 %x)
  call void @jl_safepoint()
  store ptr addrspace(10) %v, ptr %roots
  call void @use(ptr %roots)
  ret void
}
