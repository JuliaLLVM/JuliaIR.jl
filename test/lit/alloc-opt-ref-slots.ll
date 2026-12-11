; AllocOpt moves an allocation whose fields are all references, read at an unknown offset,
; to the stack whole, as an array of references. Since Julia 1.13.4 the code generator leaves
; the fields `new` doesn't set to be cleared when the GC lowers the allocation, so the
; array is cleared where the allocation was, every time it runs, unless the allocation is
; marked uninitialized. The C++ pass doesn't clear it yet (fix in
; JuliaLang/julia#65612), which turns reads of undefined fields into undefined behavior.
; The lifetime markers lost their size argument in LLVM 22.

; RUN: opt -passes='function(jl-alloc-opt)' -S %s | FileCheck %s

target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128-ni:10:11:12:13"

@tag = external addrspace(10) global {}

declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
declare void @use(ptr addrspace(10))

; CHECK-LABEL: @refs_unknown_offset(
; CHECK: %v = alloca ptr addrspace(10), i64 2, align 16
; CHECK: loop:
; CHECK: call void @llvm.lifetime.start.p0({{(i64 16, )?}}ptr %v)
; CHECK-NEXT: call void @llvm.memset.p0.i64(ptr align 16 %v, i8 0, i64 16, i1 false)
; CHECK: load atomic ptr addrspace(10), ptr %fld unordered, align 8
; CHECK-NOT: @julia.gc_alloc_obj
; CHECK: ret void
define void @refs_unknown_offset(i64 %i) {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  br label %loop
loop:
  %k = phi i64 [ 0, %top ], [ %k1, %loop ]
  %v = call noalias nonnull align 8 dereferenceable(16) ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag) #0
  %v_derived = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %fld = getelementptr [8 x i8], ptr addrspace(11) %v_derived, i64 %i
  %ref = load atomic ptr addrspace(10), ptr addrspace(11) %fld unordered, align 8
  call void @use(ptr addrspace(10) %ref)
  %k1 = add i64 %k, 1
  %done = icmp eq i64 %k1, 2
  br i1 %done, label %exit, label %loop
exit:
  ret void
}

; an uninitialized allocation (all of its fields are stored right after it) isn't cleared
; CHECK-LABEL: @refs_unknown_offset_uninitialized(
; CHECK: %v = alloca ptr addrspace(10), i64 2, align 16
; CHECK-NOT: @llvm.memset
; CHECK: load atomic ptr addrspace(10), ptr %fld unordered, align 8
; CHECK-NOT: @llvm.memset
; CHECK: ret void
define void @refs_unknown_offset_uninitialized(i64 %i, ptr addrspace(10) %a, ptr addrspace(10) %b) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias nonnull align 8 dereferenceable(16) ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag) #1
  %v_derived = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  store atomic ptr addrspace(10) %a, ptr addrspace(11) %v_derived release, align 8
  %f1 = getelementptr inbounds i8, ptr addrspace(11) %v_derived, i64 8
  store atomic ptr addrspace(10) %b, ptr addrspace(11) %f1 release, align 8
  %fld = getelementptr [8 x i8], ptr addrspace(11) %v_derived, i64 %i
  %ref = load atomic ptr addrspace(10), ptr addrspace(11) %fld unordered, align 8
  call void @use(ptr addrspace(10) %ref)
  ret void
}

attributes #0 = { allockind("alloc") }
attributes #1 = { allockind("alloc,uninitialized") }
