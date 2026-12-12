; A GC frame whose push is followed by an allocation with a debug location: Julia 1.10's
; FinalLowerGC gives the push that location, later versions the push intrinsic's (none)
target datalayout = "e-m:e-i64:64-n8:16:32:64-S128-ni:10:11:12:13"
target triple = "x86_64-unknown-linux-gnu"

@tag = external addrspace(10) global {}, align 16

declare ptr @julia.get_pgcstack()
declare noalias nonnull ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
declare void @safepoint()
declare void @use(ptr addrspace(10))

define void @frame_debugloc(ptr %task) !dbg !4 {
top:
  %pgcstack = call ptr @julia.get_pgcstack()
  %v = call ptr addrspace(10) @julia.gc_alloc_obj(ptr %task, i64 8, ptr addrspace(10) @tag), !dbg !10
  call void @safepoint(), !dbg !11
  call void @use(ptr addrspace(10) %v), !dbg !12
  ret void, !dbg !13
}

!llvm.dbg.cu = !{!1}
!llvm.module.flags = !{!3}
!0 = !{}
!1 = distinct !DICompileUnit(language: DW_LANG_Julia, file: !2, producer: "julia", isOptimized: true, runtimeVersion: 0, emissionKind: FullDebug)
!2 = !DIFile(filename: "f.jl", directory: ".")
!3 = !{i32 2, !"Debug Info Version", i32 3}
!4 = distinct !DISubprogram(name: "frame_debugloc", scope: !2, file: !2, line: 1, type: !5, scopeLine: 1, spFlags: DISPFlagDefinition, unit: !1)
!5 = !DISubroutineType(types: !0)
!10 = !DILocation(line: 10, scope: !4)
!11 = !DILocation(line: 11, scope: !4)
!12 = !DILocation(line: 12, scope: !4)
!13 = !DILocation(line: 13, scope: !4)
