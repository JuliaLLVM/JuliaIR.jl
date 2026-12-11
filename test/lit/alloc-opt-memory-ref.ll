; A Memory holding a reference stays on the heap when it can't be split: moved to the stack
; as an array of references, its unboxed header (length and data pointer) would be scanned
; as references.
; REQUIRES: julia-ge-1.14
; RUN: opt -passes='function(jl-alloc-opt)' -S %s | FileCheck %s

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128-ni:10:11:12:13"
@tag = external global {}
declare ptr @julia.get_pgcstack()
declare noalias nonnull ptr addrspace(10) @julia.gc_alloc_memory(ptr, i64, ptr addrspace(10), i64, i1)
declare token @llvm.julia.gc_preserve_begin(...)
declare void @llvm.julia.gc_preserve_end(token)
declare void @g()

; Unlike Julia's IR, nothing stores the length, so only the header is unboxed; the store at
; an unknown offset prevents splitting, and the preserve keeps the allocation alive.
; CHECK-LABEL: @unknown_offset(
; CHECK-NOT: alloca
; CHECK: %mem = call {{.*}} @julia.gc_alloc_memory(
; CHECK: call token (...) @llvm.julia.gc_preserve_begin(ptr addrspace(10) %mem)
define void @unknown_offset(ptr addrspace(10) %x, i64 %n) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %task = getelementptr inbounds i8, ptr %pgcstack, i64 -152
  %mem = call noalias nonnull align 16 ptr addrspace(10) @julia.gc_alloc_memory(ptr %task, i64 24, ptr addrspace(10) addrspacecast (ptr @tag to ptr addrspace(10)), i64 3, i1 false)
  %d = addrspacecast ptr addrspace(10) %mem to ptr addrspace(11)
  %f = getelementptr inbounds i8, ptr addrspace(11) %d, i64 16
  store ptr addrspace(10) %x, ptr addrspace(11) %f, align 8
  %g = getelementptr inbounds i8, ptr addrspace(11) %d, i64 %n
  store ptr addrspace(10) %x, ptr addrspace(11) %g, align 8
  %t = call token (...) @llvm.julia.gc_preserve_begin(ptr addrspace(10) %mem)
  call void @g()
  call void @llvm.julia.gc_preserve_end(token %t)
  ret void
}
