; AllocOpt treats volatile accesses to an allocation like the C++ pass does, which doesn't
; look at volatility to delete, split or move an allocation (only to forward the data
; pointer of a Memory): a dead allocation is deleted with its volatile stores and memsets,
; a split one gets plain loads and stores in its slots (atomics lowered to plain ones),
; and one moved to the stack whole keeps its accesses as they are. Julia's code generator
; makes no volatile access to a GC allocation; an `llvmcall` that receives the object can.
; RUN: opt -passes='function(jl-alloc-opt)' -S %s | FileCheck %s

target datalayout = "e-p:64:64-i64:64-n8:16:32:64-S128-ni:10:11:12:13"
@tag = external addrspace(10) global {}
declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
declare void @llvm.memset.p11.i64(ptr addrspace(11), i8, i64, i1 immarg)

; nothing reads the object: deleted with the volatile store
; CHECK-LABEL: @volatile_store(
; CHECK-NEXT: %pgcstack = call ptr @julia.get_pgcstack()
; CHECK-NEXT: ret void
define void @volatile_store() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store volatile i64 1, ptr addrspace(11) %base
  ret void
}

; CHECK-LABEL: @volatile_memset(
; CHECK-NEXT: %pgcstack = call ptr @julia.get_pgcstack()
; CHECK-NEXT: ret void
define void @volatile_memset() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  call void @llvm.memset.p11.i64(ptr addrspace(11) %base, i8 0, i64 8, i1 true)
  ret void
}

; split: the store to and the load from the slot are plain ones
; CHECK-LABEL: @volatile_load(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: store i64 1, ptr [[SLOT]]
; CHECK-NEXT: [[V:%.*]] = load i64, ptr [[SLOT]]
; CHECK-NEXT: ret i64 [[V]]
define i64 @volatile_load() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store volatile i64 1, ptr addrspace(11) %base
  %v = load volatile i64, ptr addrspace(11) %base
  ret i64 %v
}

; split: the memset of the slot is a plain one
; CHECK-LABEL: @volatile_memset_split(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: call void @llvm.memset.p0.i64(ptr [[SLOT]], i8 1, i64 8, i1 false)
; CHECK-NEXT: [[V:%.*]] = load i64, ptr [[SLOT]]
; CHECK-NEXT: ret i64 [[V]]
define i64 @volatile_memset_split() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  call void @llvm.memset.p11.i64(ptr addrspace(11) %base, i8 1, i64 8, i1 true)
  %v = load i64, ptr addrspace(11) %base
  ret i64 %v
}

; split: the volatile store to the field that nothing reads is dropped
; CHECK-LABEL: @volatile_fields(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: alloca
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: store i64 %x, ptr [[SLOT]]
; CHECK-NEXT: [[V:%.*]] = load i64, ptr [[SLOT]]
; CHECK-NEXT: ret i64 [[V]]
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

; split: lowered like LLVM's lowerAtomicRMWInst, to a plain load and store
; CHECK-LABEL: @volatile_atomic(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: atomicrmw
; CHECK: store i64 1, ptr [[SLOT]]
; CHECK-NEXT: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 8
; CHECK-NEXT: %new = add i64 [[OLD]], 1
; CHECK-NEXT: store i64 %new, ptr [[SLOT]], align 8
; CHECK-NEXT: ret i64 [[OLD]]
define i64 @volatile_atomic() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 1, ptr addrspace(11) %base
  %v = atomicrmw volatile add ptr addrspace(11) %base, i64 1 monotonic
  ret i64 %v
}

; split: lowered like LLVM's lowerAtomicCmpXchgInst, to a plain load and an unconditional
; store of a select
; CHECK-LABEL: @volatile_cmpxchg(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: cmpxchg
; CHECK: store i64 1, ptr [[SLOT]]
; CHECK-NEXT: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 8
; CHECK-NEXT: [[EQ:%.*]] = icmp eq i64 [[OLD]], 1
; CHECK-NEXT: [[NEW:%.*]] = select i1 [[EQ]], i64 2, i64 [[OLD]]
; CHECK-NEXT: store i64 [[NEW]], ptr [[SLOT]], align 8
; CHECK-NOT: br
; CHECK: ret i64
define i64 @volatile_cmpxchg() {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  store i64 1, ptr addrspace(11) %base
  %r = cmpxchg volatile ptr addrspace(11) %base, i64 1, i64 2 monotonic monotonic
  %v = extractvalue { i64, i1 } %r, 0
  ret i64 %v
}

; split: the reference slot is promoted to a register
; CHECK-LABEL: @volatile_ref(
; CHECK-NEXT: %pgcstack = call ptr @julia.get_pgcstack()
; CHECK-NEXT: ret ptr addrspace(10) null
define ptr addrspace(10) @volatile_ref(ptr addrspace(10) %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  %v = load volatile ptr addrspace(10), ptr addrspace(11) %base
  store ptr addrspace(10) %x, ptr addrspace(11) %base
  ret ptr addrspace(10) %v
}

; an access at an unknown offset: moved to the stack whole, where the accesses stay
; volatile
; CHECK-LABEL: @volatile_moved(
; CHECK: %obj = alloca
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: call void @llvm.memset.p0.i64(ptr {{.*}}%obj, i8 0, i64 16, i1 true)
; CHECK: %field = getelementptr inbounds i64, ptr %obj, i64 %i
; CHECK-NEXT: store volatile i64 %x, ptr %field
; CHECK-NEXT: %v = load volatile i64, ptr %obj
define i64 @volatile_moved(i64 %i, i64 %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag)
  %base = addrspacecast ptr addrspace(10) %obj to ptr addrspace(11)
  call void @llvm.memset.p11.i64(ptr addrspace(11) %base, i8 0, i64 16, i1 true)
  %field = getelementptr inbounds i64, ptr addrspace(11) %base, i64 %i
  store volatile i64 %x, ptr addrspace(11) %field
  %v = load volatile i64, ptr addrspace(11) %base
  ret i64 %v
}
