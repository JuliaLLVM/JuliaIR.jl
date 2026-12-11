# A precompilation workload: run the ports on the IR that Julia's code generator emits, the
# way `jlopt` and compilers that use the ports in-process do, so that their first run in a
# process doesn't compile them.
#
# What a pass compiles depends on what the IR contains: a pass that finds nothing to do
# returns before reaching most of its code. The IR therefore comes from small Julia
# functions that each contain what some of the passes work on, compiled by the running
# Julia (so it is of that version's dialect), and run through Julia's pipeline and through
# each pass on its own, with the options that select other paths.

mutable struct WorkloadObject
    x::Float64
    n::Int
    ref::Any
end

mutable struct WorkloadCounter
    @atomic n::Int
end

# allocations that do and don't escape, a loop, a bounds check that throws, and an
# exception handler (lowered by LowerExcHandlers up to Julia 1.12)
function workload_function(xs::Vector{Float64}, n::Int)
    acc = Ref(0.0)
    for i in 1:n
        acc[] += xs[i] * 2.0
    end
    r = try
        n > 0 ? acc[] : error("empty")
    catch
        0.0
    end
    return [r]
end

# for AllocOpt, an object of which only the fields are used (split into its fields on the
# stack) and one whose address is taken (moved to the stack as a whole); for
# LateLowerGCFrame and FinalLowerGC, objects that escape, are stored into each other
# (write barriers) and live across calls (GC roots), and allocations in a loop
function workload_allocations(x::Float64, n::Int, v::Vector{Any})
    split = WorkloadObject(x, n, nothing)
    split.n += 1
    moved = Ref(n)
    m = GC.@preserve moved unsafe_load(Base.unsafe_convert(Ptr{Int}, moved))
    escaped = WorkloadObject(x, m, nothing)
    push!(v, escaped)
    escaped.ref = Some(split.n)
    for i in 1:n
        push!(v, WorkloadObject(x, i, v))
    end
    return split.x + m
end

# reductions in a `@simd` loop (LowerSIMDLoop, and MultiVersioning, which clones functions
# with loops), a contractable multiply-add (CombineMulAdd), a CPU feature query
# (CPUFeatures), `Float16` arithmetic (DemoteFloat16), and atomic modifications
# (ExpandAtomicModify, from Julia 1.13 on)
function workload_arithmetic(xs::Vector{Float64}, ys::Vector{Int}, h::Float16,
                             c::WorkloadCounter)
    s, p, d, q, t = 0.0, 1.0, 0.0, 1.0, 0
    @simd for i in eachindex(xs, ys)
        @inbounds begin
            s += xs[i]
            p *= xs[i]
            d -= xs[i]
            q /= xs[i]
            t += ys[i]
        end
    end
    # (a multiply without fast-math flags, which CombineMulAdd marks as contractable)
    r = Base.FastMath.add_fast(s * p, d)
    r = Core.Intrinsics.have_fma(Float64) ? fma(r, q, d) : r * q + d
    @atomic c.n += t
    @atomic c.n max t
    return r + Float64(h * h + h)
end

# a cancellation point (CancellationLowering, from Julia 1.15 on)
function workload_cancellation(xs::Vector{Float64})
    s = 0.0
    for x in xs
        @static if isdefined(Base, Symbol("@cancel_check"))
            Base.@cancel_check
        end
        s += x
    end
    return s
end

const WORKLOAD_FUNCTIONS = [
    (workload_function, Tuple{Vector{Float64},Int}),
    (workload_allocations, Tuple{Float64,Int,Vector{Any}}),
    (workload_arithmetic, Tuple{Vector{Float64},Vector{Int},Float16,WorkloadCounter}),
    (workload_cancellation, Tuple{Vector{Float64}}),
]

# Pipelines that run some of the passes on their own, by the names of Julia's passes
# (mapped to the ports, as `jlopt` and lit tests use them) or the ports' names, with
# options that select other paths: LowerPTLS through a getter at a given address, and
# runtime facts given explicitly.
const WORKLOAD_PIPELINES = [
    "function(AllocOpt)",
    "function(LateLowerGCFrame),FinalLowerGC,LowerPTLSPass",
    "function(LateLowerGCFrame<task-gcstack=152;task-ptls=168;tls-safepoint=16;tls-gc-state=25>)",
    "jl-lower-ptls<tls-offset=-1;pgcstack-getter=0x1000;pgcstack-key=0x2000>",
    "function(GCInvariantVerifier<strong>)",
    "function(PropagateJuliaAddrspaces,dce)",
    "function(loop-mssa(JuliaLICM))",
    "function(loop-mssa(LowerSIMDLoop))",
    "function(jl-demote-float16<fp16=demote;bf16=demote>,jl-combine-muladd)",
    "function(jl-expand-atomic-modify)",
    "function(jl-cancellation-lowering)",
    "function(jl-lower-exc-handlers)",
    "CPUFeatures",
    "RemoveNI",
    "jl-remove-addrspaces",
    "jl-remove-all-addrspaces",
]

# LowerPTLS for system images and for code that reads thread-local storage through the
# thread pointer, for x86-64 Linux whatever the host: on some hosts (PowerPC, and RISC-V
# before Julia 1.12) the pass can't read the thread pointer and throws
const WORKLOAD_TLS_PIPELINES = [
    "jl-lower-ptls<imaging;tls-elf-support=yes>",
    "jl-lower-ptls<tls-offset=-8;tls-elf-support=yes>",
]

# Julia gives the modules of system and package images, which MultiVersioning clones, a
# table of their functions and the targets in module flags: those of a module that holds
# one function, with two targets that don't depend on the host, the second of which
# clones functions with loops
function multiversioning_ir(ir::String)
    fname = match(r"^define [^@]*(@(\"[^\"]+\"|[\w.$]+))\("m, ir)[1]
    flags = encode_flags(MultiVersioningTarget("generic", ""; clone=(:loop,)),
                         Dialect(VERSION))
    return ir * """
        @jl_fvars = global [1 x ptr] [ptr $fname]
        @jl_fvar_idxs = global [1 x i32] [i32 0]
        @jl_gvars = global [0 x ptr] zeroinitializer
        @jl_gvar_idxs = global [0 x i32] zeroinitializer
        !llvm.module.flags = !{!9000, !9001}
        !9000 = !{i32 1, !"julia.mv.enable", i32 1}
        !9001 = !{i32 1, !"julia.mv.specs", !9002}
        !9002 = !{!9003, !9004}
        !9003 = !{!"generic", !"", i32 0, i32 0}
        !9004 = !{!"generic", !"", i32 0, i32 $flags}
        """
end

# An allocation that AllocOpt splits into its fields on the stack: one whose fields are
# only stored to and loaded from, and that is preserved and has its type queried. Julia's
# own optimizer removes such allocations before its code generator emits them, but
# inlining in LLVM's pipeline (or in GPU back-ends) leaves them.
const ALLOC_OPT_IR = """
    @tag = external addrspace(10) global {}

    declare ptr @julia.get_pgcstack()
    declare noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr, i64, ptr addrspace(10))
    declare ptr addrspace(10) @julia.typeof(ptr addrspace(10))
    declare token @llvm.julia.gc_preserve_begin(...)
    declare void @llvm.julia.gc_preserve_end(token)
    declare void @external(ptr addrspace(10))
    declare void @ccall_roots()

    define i64 @split(i64 %x, ptr addrspace(10) %w) {
      %pgcstack = call ptr @julia.get_pgcstack()
      %v = call noalias ptr addrspace(10) @julia.gc_alloc_obj(ptr %pgcstack, i64 16, ptr addrspace(10) @tag)
      %d = addrspacecast ptr addrspace(10) %v to ptr addrspace(11)
      store ptr addrspace(10) %w, ptr addrspace(11) %d, align 8
      %f = getelementptr inbounds i8, ptr addrspace(11) %d, i64 8
      store i64 %x, ptr addrspace(11) %f, align 8
      %tok = call token (...) @llvm.julia.gc_preserve_begin(ptr addrspace(10) %v)
      call void @ccall_roots() [ "jl_roots"(ptr addrspace(10) %v) ]
      call void @llvm.julia.gc_preserve_end(token %tok)
      %t = call ptr addrspace(10) @julia.typeof(ptr addrspace(10) %v)
      call void @external(ptr addrspace(10) %t)
      %l = load i64, ptr addrspace(11) %f, align 8
      %r = load ptr addrspace(10), ptr addrspace(11) %d, align 8
      call void @external(ptr addrspace(10) %r)
      ret i64 %l
    }
    """

# The IR that GPU back-ends give LateGCCleanup, which Julia's code generator doesn't emit
# for the CPU: functions without a GC stack, with references to objects and the
# intrinsics that only matter to GC root placement (the same IR in every dialect).
const LATE_GC_CLEANUP_IR = """
    declare nonnull ptr addrspace(10) @julia.call(ptr, ptr addrspace(10), ...)
    declare ptr addrspace(10) @ijl_apply_generic(ptr addrspace(10), ptr, i32)
    declare token @llvm.julia.gc_preserve_begin(...)
    declare void @llvm.julia.gc_preserve_end(token)
    declare ptr @julia.pointer_from_objref(ptr addrspace(10))
    declare void @use(ptr addrspace(10))

    define i64 @preserve(ptr addrspace(10) %obj, ptr addrspace(11) %derived) {
      %tok = call token (...) @llvm.julia.gc_preserve_begin(ptr addrspace(10) %obj)
      %ptr = call ptr @julia.pointer_from_objref(ptr addrspace(10) %obj)
      %val = load i64, ptr %ptr, align 8
      %inv = load i64, ptr addrspace(11) %derived, align 8, !invariant.load !0
      call void @llvm.julia.gc_preserve_end(token %tok)
      %sum = add i64 %val, %inv
      ret i64 %sum
    }

    define { ptr addrspace(10), i64 } @calls(ptr addrspace(10) %f, ptr addrspace(10) %a) {
      %r = call ptr addrspace(10) (ptr, ptr addrspace(10), ...) @julia.call(ptr @ijl_apply_generic, ptr addrspace(10) %f, ptr addrspace(10) %a)
      call void @use(ptr addrspace(10) %r) [ "jl_roots"(ptr addrspace(10) %a) ]
      %agg = insertvalue { ptr addrspace(10), i64 } undef, ptr addrspace(10) %r, 0
      ret { ptr addrspace(10), i64 } %agg
    }

    !0 = !{}
    """

@setup_workload begin
    # the unoptimized IR of the running Julia, which is what its pipeline starts from (with
    # typed pointers on Julia 1.10, which parsing into an opaque-pointer context upgrades)
    code_llvm = Base.require(INTERACTIVE_UTILS).code_llvm
    irs = map(WORKLOAD_FUNCTIONS) do (f, tt)
        sprint(io -> code_llvm(io, f, tt; raw=true, optimize=false, dump_module=true,
                               debuginfo=:none))
    end

    @compile_workload begin
        run(args, ir) = jlopt(args; stdin=IOBuffer(ir), stdout=IOBuffer())
        # `jlopt_main` reports the errors of `jlopt`
        function run_failing(args, ir)
            try
                run(args, ir)
            catch err
                error_report(err, catch_backtrace())
            end
        end

        for ir in irs
            # Julia's pipeline, writing textual IR and bitcode
            run(["-passes=julia<level=2>", "-S"], ir)
            run(["-passes=julia<level=2>"], ir)
            for passes in WORKLOAD_PIPELINES
                run(["-passes=$passes", "-S"], ir)
            end
            for passes in WORKLOAD_TLS_PIPELINES
                run(["-mtriple=x86_64-unknown-linux-gnu", "-passes=$passes", "-S"], ir)
            end
            # the legacy pass manager's syntax, as Julia 1.10's tests use it
            run(["-enable-new-pm=0", "-AllocOpt", "-LateLowerGCFrame", "-S"], ir)
            # LateGCCleanup rejects the functions Julia emits for the CPU, which need a
            # GC frame
            run_failing(["-passes=function(jl-late-gc-cleanup)", "-S"], ir)
        end
        run(["-passes=function(jl-late-gc-cleanup)", "-S"], LATE_GC_CLEANUP_IR)
        run(["-passes=function(AllocOpt)", "-S"], ALLOC_OPT_IR)
        run(["-passes=JuliaMultiVersioning", "-S"], multiversioning_ir(irs[3]))
        run_failing(["-frobnicate"], irs[1])
        run_failing(["-passes=jl-no-such-pass"], irs[1])
        # (not run, as it writes to stderr)
        precompile(jlopt_main, (Vector{String},))

        # the API that compilers use
        @dispose ctx=Context(; opaque_pointers=true) begin
            @dispose mod=parse(LLVM.Module, irs[1]) begin
                optimize!(mod; ports=true)
            end
        end
    end

    # what the workload cached is specific to this process
    clear_caches!()
end
