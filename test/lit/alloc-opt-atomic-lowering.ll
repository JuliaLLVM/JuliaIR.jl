; AllocOpt lowers the atomicrmw and cmpxchg it moves to the slots of a split allocation
; like LLVM's lowerAtomicRMWInst and lowerAtomicCmpXchgInst, which the C++ pass calls:
; plain accesses with the ABI alignment of the type, whatever the instruction's (from
; LLVM 20 on, a cmpxchg keeps its own), and from LLVM 17 on, in a strictfp function, the
; value of an atomicrmw computed by a builder in constrained floating-point mode. The
; output is that of Julia's C++ pass on Julia 1.13 (LLVM 20) and later, and of LLVM's
; LowerAtomic pass on the slots for older versions of LLVM.

; RUN: split-file %s %t
; RUN: opt -passes='function(jl-alloc-opt)' -S %t/main.ll | FileCheck %t/main.ll --check-prefixes=CHECK,%if llvm-ge-17 %{STRICT%} %else %{PLAIN%},%if llvm-ge-20 %{OWN%} %else %{ABI%}
; RUN: %if llvm-ge-20 %{ opt -passes='function(jl-alloc-opt)' -S %t/usub-sat.ll | FileCheck %t/usub-sat.ll %}
; RUN: %if llvm-ge-23 %{ opt -passes='function(jl-alloc-opt)' -S %t/maximumnum.ll | FileCheck %t/maximumnum.ll %}

;--- main.ll
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128-ni:10:11:12:13"

@tag = external addrspace(10) global {}

declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
declare float @value()

; CHECK-LABEL: @rmw_int(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 8
; CHECK-NEXT: %new = add i64 [[OLD]], %x
; CHECK-NEXT: store i64 %new, ptr [[SLOT]], align 8
; CHECK-NEXT: ret i64 [[OLD]]
define i64 @rmw_int(i64 %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw add ptr addrspace(11) %d, i64 %x seq_cst, align 16
  ret i64 %old
}

; CHECK-LABEL: @rmw_fp(
; CHECK: [[SLOT:%.*]] = alloca double
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load double, ptr [[SLOT]], align 8
; CHECK-NEXT: %new = fadd double [[OLD]], %x
; CHECK-NEXT: store double %new, ptr [[SLOT]], align 8
; CHECK-NEXT: ret double [[OLD]]
define double @rmw_fp(double %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw fadd ptr addrspace(11) %d, double %x seq_cst, align 16
  ret double %old
}

; CHECK-LABEL: @rmw_fp_strictfp(
; CHECK: [[SLOT:%.*]] = alloca double
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load double, ptr [[SLOT]], align 8
; PLAIN-NEXT: %new = fsub double [[OLD]], %x
; STRICT-NEXT: %new = call double @llvm.experimental.constrained.fsub.f64(double [[OLD]], double %x, metadata !"round.dynamic", metadata !"fpexcept.strict") [[STRICTFP:#[0-9]+]]
; CHECK-NEXT: store double %new, ptr [[SLOT]], align 8
; CHECK-NEXT: ret double [[OLD]]
define double @rmw_fp_strictfp(double %x) strictfp {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw fsub ptr addrspace(11) %d, double %x seq_cst, align 8
  ret double %old
}

; CHECK-LABEL: @rmw_fmax_strictfp(
; CHECK: [[SLOT:%.*]] = alloca float
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load float, ptr [[SLOT]], align 4
; PLAIN-NEXT: [[NEW:%[0-9]+]] = call float @llvm.maxnum.f32(float [[OLD]], float %x){{$}}
; STRICT-NEXT: [[NEW:%[0-9]+]] = call float @llvm.experimental.constrained.maxnum.f32(float [[OLD]], float %x, metadata !"fpexcept.strict") [[STRICTFP]]
; CHECK-NEXT: store float [[NEW]], ptr [[SLOT]], align 4
; CHECK-NEXT: ret float [[OLD]]
define float @rmw_fmax_strictfp(float %x) strictfp {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw fmax ptr addrspace(11) %d, float %x seq_cst, align 4
  ret float %old
}

; xchg stores the operand itself, so the call that computes it stays as it is
; CHECK-LABEL: @rmw_xchg_strictfp(
; CHECK: [[SLOT:%.*]] = alloca float
; CHECK-NOT: atomicrmw
; CHECK: %x = call float @value(){{$}}
; CHECK-NEXT: [[OLD:%.*]] = load float, ptr [[SLOT]], align 4
; CHECK-NEXT: store float %x, ptr [[SLOT]], align 4
; CHECK-NEXT: ret float [[OLD]]
define float @rmw_xchg_strictfp() strictfp {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %x = call float @value()
  %old = atomicrmw xchg ptr addrspace(11) %d, float %x seq_cst, align 4
  ret float %old
}

; CHECK-LABEL: @cmpxchg(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: cmpxchg
; ABI: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 8
; OWN: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 16
; CHECK-NEXT: [[EQ:%.*]] = icmp eq i64 [[OLD]], 0
; CHECK-NEXT: [[NEW:%.*]] = select i1 [[EQ]], i64 %x, i64 [[OLD]]
; ABI-NEXT: store i64 [[NEW]], ptr [[SLOT]], align 8
; OWN-NEXT: store i64 [[NEW]], ptr [[SLOT]], align 16
; CHECK-NEXT: [[PART:%.*]] = insertvalue { i64, i1 } poison, i64 [[OLD]], 0
; CHECK-NEXT: [[PAIR:%.*]] = insertvalue { i64, i1 } [[PART]], i1 [[EQ]], 1
; CHECK-NEXT: ret { i64, i1 } [[PAIR]]
define { i64, i1 } @cmpxchg(i64 %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %pair = cmpxchg ptr addrspace(11) %d, i64 0, i64 %x seq_cst monotonic, align 16
  ret { i64, i1 } %pair
}

; STRICT: attributes [[STRICTFP]] = { strictfp }

;--- usub-sat.ll
; with the builder in constrained floating-point mode, the call of an intrinsic that
; computes an integer is strictfp too
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128-ni:10:11:12:13"

@tag = external addrspace(10) global {}

declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))

; CHECK-LABEL: @rmw_usub_sat_strictfp(
; CHECK: [[SLOT:%.*]] = alloca i64
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load i64, ptr [[SLOT]], align 8
; CHECK-NEXT: %new = call i64 @llvm.usub.sat.i64(i64 [[OLD]], i64 %x) [[STRICTFP:#[0-9]+]]
; CHECK-NEXT: store i64 %new, ptr [[SLOT]], align 8
; CHECK-NEXT: ret i64 [[OLD]]
define i64 @rmw_usub_sat_strictfp(i64 %x) strictfp {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw usub_sat ptr addrspace(11) %d, i64 %x seq_cst, align 8
  ret i64 %old
}

; CHECK: attributes [[STRICTFP]] = { strictfp }

;--- maximumnum.ll
; the operations of LLVM 23, which LLVM.jl's `atomic_rmw_value!` doesn't know
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128-ni:10:11:12:13"

@tag = external addrspace(10) global {}

declare ptr @julia.get_pgcstack()
declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))

; CHECK-LABEL: @rmw_fmaximumnum(
; CHECK: [[SLOT:%.*]] = alloca float
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load float, ptr [[SLOT]], align 4
; CHECK-NEXT: [[NEW:%[0-9]+]] = call float @llvm.maximumnum.f32(float [[OLD]], float %x){{$}}
; CHECK-NEXT: store float [[NEW]], ptr [[SLOT]], align 4
; CHECK-NEXT: ret float [[OLD]]
define float @rmw_fmaximumnum(float %x) {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw fmaximumnum ptr addrspace(11) %d, float %x seq_cst, align 4
  ret float %old
}

; CHECK-LABEL: @rmw_fminimumnum_strictfp(
; CHECK: [[SLOT:%.*]] = alloca float
; CHECK-NOT: atomicrmw
; CHECK: [[OLD:%.*]] = load float, ptr [[SLOT]], align 4
; CHECK-NEXT: [[NEW:%[0-9]+]] = call float @llvm.minimumnum.f32(float [[OLD]], float %x) [[STRICTFP:#[0-9]+]]
; CHECK-NEXT: store float [[NEW]], ptr [[SLOT]], align 4
; CHECK-NEXT: ret float [[OLD]]
define float @rmw_fminimumnum_strictfp(float %x) strictfp {
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 8, ptr addrspace(10) @tag)
  %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
  %old = atomicrmw fminimumnum ptr addrspace(11) %d, float %x seq_cst, align 4
  ret float %old
}

; CHECK: attributes [[STRICTFP]] = { strictfp }
