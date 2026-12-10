; Volatile accesses remain observable even when an allocation does not escape. Unlike the
; C++ pass, AllocOpt never deletes or splits an allocation with volatile accesses, which
; would drop them or make them ordinary. It moves such an allocation to the stack whole,
; with its accesses still volatile, unless it holds references.
; RUN: opt -passes='function(jl-alloc-opt)' -S %s | FileCheck %s

target datalayout = "e-p:64:64-i64:64-n8:16:32:64-S128-ni:10:11:12:13"
@tag = external addrspace(10) global {}
declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
declare void @llvm.memset.p11.i64(ptr addrspace(11), i8, i64, i1 immarg)

; nothing reads the object, which the C++ pass deletes
; CHECK-LABEL: @volatile_store(
; CHECK: %obj = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: store volatile i64 1, ptr %obj
define void @volatile_store() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store volatile i64 1, ptr addrspace(11) %base
  ret void
}

; CHECK-LABEL: @volatile_load(
; CHECK: %obj = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: store i64 1, ptr %obj
; CHECK: %v = load volatile i64, ptr %obj
define i64 @volatile_load() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 1, ptr addrspace(11) %base
  %v = load volatile i64, ptr addrspace(11) %base
  ret i64 %v
}

; CHECK-LABEL: @volatile_memset(
; CHECK: %obj = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: call void @llvm.memset.p0.i64(ptr %obj, i8 0, i64 8, i1 true)
define void @volatile_memset() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  call void @llvm.memset.p11.i64(ptr addrspace(11) %base, i8 0, i64 8, i1 true)
  ret void
}

; CHECK-LABEL: @volatile_atomic(
; CHECK: %obj = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: %v = atomicrmw volatile add ptr %obj, i64 1 monotonic
define i64 @volatile_atomic() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 1, ptr addrspace(11) %base
  %v = atomicrmw volatile add ptr addrspace(11) %base, i64 1 monotonic
  ret i64 %v
}

; CHECK-LABEL: @volatile_cmpxchg(
; CHECK: %obj = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: %r = cmpxchg volatile ptr %obj, i64 1, i64 2 monotonic monotonic
define i64 @volatile_cmpxchg() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 1, ptr addrspace(11) %base
  %r = cmpxchg volatile ptr addrspace(11) %base, i64 1, i64 2 monotonic monotonic
  %v = extractvalue { i64, i1 } %r, 0
  ret i64 %v
}

; two fields, which the C++ pass splits, dropping the store to the field that nothing
; reads: moved whole instead
; CHECK-LABEL: @volatile_fields(
; CHECK: %obj = alloca
; CHECK-NOT: alloca
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: %field = getelementptr inbounds i8, ptr %obj, i64 8
; CHECK: store volatile i64 %y, ptr %field
; CHECK: %v = load i64, ptr %obj
define i64 @volatile_fields(i64 %x, i64 %y) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 %x, ptr addrspace(11) %base
  %field = getelementptr inbounds i8, ptr addrspace(11) %base, i64 8
  store volatile i64 %y, ptr addrspace(11) %field
  %v = load i64, ptr addrspace(11) %base
  ret i64 %v
}

; Objects with references stay on the heap: moved, they would become arrays of references
; whose slots aren't initialized for every allocation.

; a reference and an unboxed field
; CHECK-LABEL: @volatile_mixed(
; CHECK-NOT: alloca
; CHECK: %obj = call ptr addrspace(10) @julia.gc_alloc_obj
; CHECK: store volatile i64 %y, ptr addrspace(11) %field
define ptr addrspace(10) @volatile_mixed(ptr addrspace(10) %x, i64 %y) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store ptr addrspace(10) %x, ptr addrspace(11) %base
  %field = getelementptr inbounds i8, ptr addrspace(11) %base, i64 8
  store volatile i64 %y, ptr addrspace(11) %field
  %v = load ptr addrspace(10), ptr addrspace(11) %base
  ret ptr addrspace(10) %v
}

; CHECK-LABEL: @volatile_ref(
; CHECK-NOT: alloca
; CHECK: %obj = call ptr addrspace(10) @julia.gc_alloc_obj
; CHECK: %v = load volatile ptr addrspace(10), ptr addrspace(11) %base
define ptr addrspace(10) @volatile_ref(ptr addrspace(10) %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  %v = load volatile ptr addrspace(10), ptr addrspace(11) %base
  store ptr addrspace(10) %x, ptr addrspace(11) %base
  ret ptr addrspace(10) %v
}

; the escape analysis records no field for a `memset`, so without its volatility this
; would look like an object with only references
; CHECK-LABEL: @volatile_memset_ref(
; CHECK-NOT: alloca
; CHECK: %obj = call ptr addrspace(10) @julia.gc_alloc_obj
; CHECK: call void @llvm.memset.p11.i64(ptr addrspace(11) %field, i8 1, i64 8, i1 true)
define ptr addrspace(10) @volatile_memset_ref(ptr addrspace(10) %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store ptr addrspace(10) %x, ptr addrspace(11) %base
  %field = getelementptr inbounds i8, ptr addrspace(11) %base, i64 8
  call void @llvm.memset.p11.i64(ptr addrspace(11) %field, i8 1, i64 8, i1 true)
  %v = load ptr addrspace(10), ptr addrspace(11) %base
  ret ptr addrspace(10) %v
}
