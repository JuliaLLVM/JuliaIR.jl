; From Julia 1.14 on, `julia.cpu.have_fma.f16` (`Core.Intrinsics.have_fma(Float16)`) asks
; for half-precision arithmetic: `fullfp16` on AArch64 and 32-bit ARM, `avx512fp16` on
; x86, `zfh` on RISC-V. Like the other answers, it comes from LLVM's subtarget tables, so
; features imply others and CPUs have features, and triples whose target isn't
; registered have no FMA. Up to Julia 1.13, `f16` never has FMA (cpu-features-tokens.ll).

; REQUIRES: julia-ge-1.14
; RUN: rm -rf %t && split-file %s %t
; RUN: %if x86-registered-target %{ opt -passes=CPUFeatures -S %t/x86.ll | FileCheck %t/x86.ll --check-prefix=REGISTERED %}
; RUN: %if !x86-registered-target %{ opt -passes=CPUFeatures -S %t/x86.ll 2>%t/stderr | FileCheck %t/x86.ll --check-prefix=MISSING %}
; RUN: %if aarch64-registered-target %{ opt -passes=CPUFeatures -S %t/aarch64.ll | FileCheck %t/aarch64.ll --check-prefix=REGISTERED %}
; RUN: %if !aarch64-registered-target %{ opt -passes=CPUFeatures -S %t/aarch64.ll 2>%t/stderr | FileCheck %t/aarch64.ll --check-prefix=MISSING %}
; RUN: %if arm-registered-target %{ opt -passes=CPUFeatures -S %t/arm.ll | FileCheck %t/arm.ll --check-prefix=REGISTERED %}
; RUN: %if !arm-registered-target %{ opt -passes=CPUFeatures -S %t/arm.ll 2>%t/stderr | FileCheck %t/arm.ll --check-prefix=MISSING %}
; RUN: %if riscv-registered-target %{ opt -passes=CPUFeatures -S %t/riscv.ll | FileCheck %t/riscv.ll --check-prefix=REGISTERED %}
; RUN: %if !riscv-registered-target %{ opt -passes=CPUFeatures -S %t/riscv.ll 2>%t/stderr | FileCheck %t/riscv.ll --check-prefix=MISSING %}

;--- x86.ll
target triple = "x86_64-unknown-linux-gnu"

declare i1 @julia.cpu.have_fma.f16()

; REGISTERED-LABEL: @avx512fp16(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @avx512fp16(
; MISSING-NEXT: ret i1 false
define i1 @avx512fp16() "target-features"="+avx512fp16" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; FMA3 only covers `f32` and `f64`
; REGISTERED-LABEL: @fma(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @fma(
; MISSING-NEXT: ret i1 false
define i1 @fma() "target-features"="+fma" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; the CPU's features count, and disabling what it implies disables it
; REGISTERED-LABEL: @sapphirerapids(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @sapphirerapids(
; MISSING-NEXT: ret i1 false
define i1 @sapphirerapids() "target-cpu"="sapphirerapids" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; REGISTERED-LABEL: @sapphirerapids_noavx512f(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @sapphirerapids_noavx512f(
; MISSING-NEXT: ret i1 false
define i1 @sapphirerapids_noavx512f() "target-cpu"="sapphirerapids" "target-features"="-avx512f" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

;--- aarch64.ll
target triple = "aarch64-unknown-linux-gnu"

declare i1 @julia.cpu.have_fma.f16()
declare i1 @julia.cpu.have_fma.f64()

; REGISTERED-LABEL: @fullfp16(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @fullfp16(
; MISSING-NEXT: ret i1 false
define i1 @fullfp16() "target-features"="+neon,+fullfp16" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; `fullfp16` is optional, also for Armv8.2-A, so the generic CPU doesn't have it
; REGISTERED-LABEL: @generic(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @generic(
; MISSING-NEXT: ret i1 false
define i1 @generic() "target-features"="+neon,+v8.2a" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; REGISTERED-LABEL: @apple_m1(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @apple_m1(
; MISSING-NEXT: ret i1 false
define i1 @apple_m1() "target-cpu"="apple-m1" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; while `f64` has FMA without it
; REGISTERED-LABEL: @f64(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @f64(
; MISSING-NEXT: ret i1 false
define i1 @f64() "target-features"="-fullfp16" {
  %r = call i1 @julia.cpu.have_fma.f64()
  ret i1 %r
}

;--- arm.ll
target triple = "armv7l-unknown-linux-gnueabihf"

declare i1 @julia.cpu.have_fma.f16()
declare i1 @julia.cpu.have_fma.f32()

; REGISTERED-LABEL: @fullfp16(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @fullfp16(
; MISSING-NEXT: ret i1 false
define i1 @fullfp16() "target-features"="+fullfp16" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; VFPv4 only covers `f32` and `f64`
; REGISTERED-LABEL: @vfp4(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @vfp4(
; MISSING-NEXT: ret i1 false
define i1 @vfp4() "target-features"="+vfp4" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; REGISTERED-LABEL: @vfp4_f32(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @vfp4_f32(
; MISSING-NEXT: ret i1 false
define i1 @vfp4_f32() "target-features"="+vfp4" {
  %r = call i1 @julia.cpu.have_fma.f32()
  ret i1 %r
}

;--- riscv.ll
target triple = "riscv64-unknown-linux-gnu"

declare i1 @julia.cpu.have_fma.f16()
declare i1 @julia.cpu.have_fma.f64()

; REGISTERED-LABEL: @zfh(
; REGISTERED-NEXT: ret i1 true
; MISSING-LABEL: @zfh(
; MISSING-NEXT: ret i1 false
define i1 @zfh() "target-features"="+zfh" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; REGISTERED-LABEL: @d(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @d(
; MISSING-NEXT: ret i1 false
define i1 @d() "target-features"="+f,+d" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; Zfhmin, which Zfh implies, only converts
; REGISTERED-LABEL: @zfhmin(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @zfhmin(
; MISSING-NEXT: ret i1 false
define i1 @zfhmin() "target-features"="+zfhmin" {
  %r = call i1 @julia.cpu.have_fma.f16()
  ret i1 %r
}

; Zfh implies F, not D
; REGISTERED-LABEL: @zfh_f64(
; REGISTERED-NEXT: ret i1 false
; MISSING-LABEL: @zfh_f64(
; MISSING-NEXT: ret i1 false
define i1 @zfh_f64() "target-features"="+zfh" {
  %r = call i1 @julia.cpu.have_fma.f64()
  ret i1 %r
}
