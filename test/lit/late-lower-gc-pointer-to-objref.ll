; LateLowerGCFrame and `julia.pointer_to_objref`, which `unsafe_pointer_to_objref` lowers
; to from Julia 1.15 on (JuliaLang/julia#65207): the object is rooted from the call on, the
; call is not a safepoint, and it becomes an address space cast once the roots are placed.
; Before 1.15, it is an unknown function that modifies memory, so a safepoint that the pass
; leaves alone. Upstream's late-lower-gc.ll covers 1.15 at its pin.

; RUN: opt -passes='function(LateLowerGCFrame)' -S %s | FileCheck %s --check-prefixes=CHECK,%if julia-ge-1.15 %{INTRINSIC%} %else %{CALL%}

target datalayout = "e-m:e-i64:64-n8:16:32:64-S128-ni:10:11:12:13"
target triple = "x86_64-unknown-linux-gnu"

declare ptr @julia.get_pgcstack()
declare ptr addrspace(10) @julia.pointer_to_objref(ptr) #0
declare ptr addrspace(10) @jl_box_int64(i64)
declare void @jl_safepoint()

; the result is rooted at the next safepoint
; CHECK-LABEL: @root(
; CHECK: %gcframe = call ptr @julia.new_gc_frame(i32 1)
; INTRINSIC: %obj = addrspacecast ptr %p to ptr addrspace(10)
; CALL: %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
; CHECK-NEXT: [[SLOT:%.*]] = call ptr @julia.get_gc_frame_slot(ptr %gcframe, i32 0)
; CHECK-NEXT: store ptr addrspace(10) %obj, ptr [[SLOT]]
; CHECK-NEXT: call void @jl_safepoint()
define ptr addrspace(10) @root(ptr %p, i1 %cond) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
  call void @jl_safepoint()
  br i1 %cond, label %use, label %exit

use:
  ret ptr addrspace(10) %obj

exit:
  ret ptr addrspace(10) null
}

; the call itself is not a safepoint, so nothing needs a root
; CHECK-LABEL: @no_safepoint(
; INTRINSIC-NOT: @julia.new_gc_frame
; INTRINSIC: %obj = addrspacecast ptr %p to ptr addrspace(10)
; CALL: %gcframe = call ptr @julia.new_gc_frame(i32 1)
; CALL: store ptr addrspace(10) %aboxed, ptr
; CALL-NEXT: %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
; CHECK-NOT: @julia.pointer_to_objref
; CHECK: ret ptr addrspace(10) %aboxed
define ptr addrspace(10) @no_safepoint(ptr %p, i64 %a) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %aboxed = call ptr addrspace(10) @jl_box_int64(i64 signext %a)
  %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
  store ptr addrspace(10) %obj, ptr %p
  ret ptr addrspace(10) %aboxed
}

; without a GC stack, only the cleanup runs
; CHECK-LABEL: @no_gcstack(
; INTRINSIC-NEXT: %obj = addrspacecast ptr %p to ptr addrspace(10)
; CALL-NEXT: %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
; CHECK-NEXT: ret ptr addrspace(10) %obj
define ptr addrspace(10) @no_gcstack(ptr %p) {
  %obj = call ptr addrspace(10) @julia.pointer_to_objref(ptr %p)
  ret ptr addrspace(10) %obj
}

; as declared by Julia's code generator
attributes #0 = { nounwind willreturn norecurse nosync inaccessiblememonly }
