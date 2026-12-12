# Lower GC frames, allocations, root queuing and safepoints to Julia runtime operations.
# Julia 1.14 also lowers write barriers here. Port of `llvm-final-gc-lowering.cpp`
# and, from Julia 1.14, `llvm-final-gc-lowering-stock.cpp`.
# Version differences live in `Dialect`; deliberate changes are documented in
# docs/src/final_lower_gc.md.

# Improvements of later Julia versions that the port applies to the IR of every version, as
# keyword-only options of the pass with their defaults. They change how the pass lowers,
# not the IR or the runtime it works with, and are only turned off to compare the port
# with the C++ pass of older versions (test/differential/run.jl).
const FINAL_LOWER_GC_ADOPTED = (;
    # skip the functions of a module in which no GC intrinsic has a use (Julia 1.13,
    # JuliaLang/julia#57380)
    skip_unused = true,
    # insert the frame's allocation and push after the intrinsics, with the debug location
    # of the next instruction (Julia 1.10; 1.11 inserts them at the intrinsics, with their
    # debug location, JuliaLang/julia#50741)
    debugloc_next = false,
    # address frame slots with byte offsets, the form InstCombine canonicalizes to (Julia
    # 1.15, JuliaLang/julia#65275)
    frame_slot_bytes = true,
)

mutable struct FinalLowerGC
    dialect::Dialect
    # which of the improvements of later Julia versions apply (`FINAL_LOWER_GC_ADOPTED`)
    adopted::typeof(FINAL_LOWER_GC_ADOPTED)
    mod::LLVM.Module
    builder::IRBuilder
    gc::GCCodegen
    fns::JuliaFunctions
    # the GC stack of the function being lowered: a call in the entry block, or an argument
    pgcstack::Union{Nothing,Value}
    # the runtime functions the intrinsics are lowered to, once declared
    runtime::Dict{Symbol,LLVM.Function}
    cfg_modified::Bool
end

function FinalLowerGC(opts::PassOptions, mod::LLVM.Module, builder::IRBuilder)
    dialect = opts.dialect
    gc = GCCodegen(dialect, mod, builder, runtime_layout(dialect, mod))
    return FinalLowerGC(dialect, opts.extra[keys(FINAL_LOWER_GC_ADOPTED)], mod, builder, gc,
                        JuliaFunctions(mod, dialect), nothing,
                        Dict{Symbol,LLVM.Function}(), false)
end

# the runtime functions that FinalLowerGC declares, in the order the C++ declares them
runtime_functions(dialect::Dialect) =
    dialect.gc_alloc_reset_safe ?
        (:gc_queue_root, :gc_small_alloc, :gc_big_alloc, :gc_alloc_typed,
         :gc_queue_root_reset_safe, :gc_small_alloc_reset_safe, :gc_big_alloc_reset_safe,
         :gc_alloc_typed_reset_safe) :
        (:gc_queue_root, :gc_small_alloc, :gc_big_alloc, :gc_alloc_typed)

function declare_runtime_functions!(p::FinalLowerGC)
    for which in runtime_functions(p.dialect)
        p.runtime[which] = get_or_declare(p.gc, which; check=true)
    end
    return [p.runtime[which] for which in runtime_functions(p.dialect)]
end

parent_function(inst::Instruction) = LLVM.parent(LLVM.parent(inst))

# the calls of write barriers that FinalLowerGC lowers (Julia 1.14 and later)
function barrier_calls(p::FinalLowerGC)
    calls = Instruction[]
    for name in write_barrier_names(p.dialect)
        f = get(p.mod.functions, name, nothing)
        f === nothing && continue
        for use in LLVM.uses(f)
            call = LLVM.user(use)
            call isa LLVM.CallInst && call.called_operand == f && push!(calls, call)
        end
    end
    return calls
end

# The C++ pass calls an existing function of a runtime function's name whatever its type,
# which gives invalid IR. Check what the functions in `functions` will call, before the
# pass changes anything: the existing declarations, the calls of `julia.queue_gc_root`
# (which become calls of the runtime's function), and from Julia 1.14 on the intrinsic that
# the write barriers call.
function check_declarations(p::FinalLowerGC, functions)
    mod = p.mod
    for which in runtime_functions(p.dialect)
        name, ft = gc_declaration(p.gc, which)
        existing = get(mod.functions, name, nothing)
        existing === nothing || existing.function_type == ft ||
            throw(DeclarationError(name, string(ft), string(existing.function_type)))
    end
    queue_root = get(mod.functions, "julia.queue_gc_root", nothing)
    queue_root === nothing && return
    name, ft = gc_declaration(p.gc, :gc_queue_root)
    if any(call -> parent_function(call) in functions && !isempty(barrier_children(p, call)),
           barrier_calls(p))
        queue_root.function_type == ft ||
            throw(DeclarationError(LLVM.name(queue_root), string(ft),
                                   string(queue_root.function_type)))
    end
    for use in LLVM.uses(queue_root)
        call = LLVM.user(use)
        call isa LLVM.CallInst && call.called_operand == queue_root || continue
        parent_function(call) in functions || continue
        call.called_type == ft ||
            throw(DeclarationError(name, string(ft), string(call.called_type)))
    end
end

# the intrinsics FinalLowerGC lowers
const FINAL_GC_INTRINSICS = ("julia.new_gc_frame", "julia.get_gc_frame_slot",
                             "julia.push_gc_frame", "julia.pop_gc_frame",
                             "julia.gc_alloc_bytes", "julia.queue_gc_root",
                             "julia.safepoint")

# the write barriers, which FinalLowerGC lowers from Julia 1.14 on
write_barrier_names(dialect::Dialect) =
    dialect.gc_barrier_lowering === :deferred ? dialect.write_barriers : String[]

function has_use(mod::LLVM.Module, name::String)
    f = get(mod.functions, name, nothing)
    return f !== nothing && !isempty(f.uses)
end

# whether any function of the module uses a GC intrinsic (`skip_unused`)
should_run_final_gc(p::FinalLowerGC) =
    any(name -> has_use(p.mod, name), FINAL_GC_INTRINSICS) ||
    any(name -> has_use(p.mod, name), write_barrier_names(p.dialect))


## positions

# position the builder for the code that replaces `target`, like C++'s `IRBuilder<>`
# constructed at an instruction: before it, with its debug location, or, where Julia 1.10
# inserts after it (`IRBuilder<>(target->getNextNode())`, with `debugloc_next`), before
# the next instruction
function position_for!(p::FinalLowerGC, target::Instruction; after::Bool=false)
    at = after ? target.next::Instruction : target
    position!(p.builder, LLVM.before(at))
end


## lowerings

# `julia.new_gc_frame(n)`: a zeroed stack array of `n` roots and the frame's two header
# words
function lower_new_gc_frame!(p::FinalLowerGC, target::Instruction)
    builder = p.builder
    nroots = Int(limited_value(target.arguments[1]::LLVM.ConstantInt))
    position_for!(p, target; after=p.adopted.debugloc_next)
    T_int32 = LLVM.Int32Type()
    frame_alloca = array_alloca!(builder, p.gc.T_prjlvalue, ConstantInt(T_int32, nroots + 2))
    # LateLowerGCFrame records a stronger alignment that allocas moved into the frame need
    # (Julia 1.13, adopted for every version)
    LLVM.alignment!(frame_alloca, max(16, something(ret_align(target), 1)))
    # for targets whose allocas aren't in the generic address space
    gcframe = addrspacecast!(builder, frame_alloca, LLVM.PointerType(AS_GENERIC))
    take_name!(gcframe, target)
    # Use Julia 1.14's non-volatile memset and frame TBAA on every dialect.
    # Earlier versions accidentally passed the TBAA tag as the volatility flag.
    size = pointer_size(p.gc) * (nroots + 2)
    memset = memset!(builder, gcframe, ConstantInt(LLVM.Int8Type(), 0),
                     ConstantInt(LLVM.Int64Type(), size), 16)
    memset.metadata[LLVM.MD_tbaa] = tbaa_tags(p.gc).gcframe
    replace_uses!(target, gcframe)
    erase!(target)
end

# `julia.push_gc_frame(frame, n)`: link the frame into the task's GC stack
function lower_push_gc_frame!(p::FinalLowerGC, target::Instruction)
    builder = p.builder
    gcframe, n = target.arguments
    nroots = Int(limited_value(n::LLVM.ConstantInt))
    T_int32 = LLVM.Int32Type()
    T_ptr = LLVM.PointerType(AS_GENERIC)
    align = pointer_align(p.gc)
    position_for!(p, target; after=p.adopted.debugloc_next)
    nroots_addr = inbounds_gep!(builder, p.gc.T_prjlvalue, gcframe, [ConstantInt(T_int32, 0)],
                                "frame.nroots")
    # `JL_GC_ENCODE_PUSHARGS`
    store = store!(builder, ConstantInt(p.gc.T_size, nroots << 2), nroots_addr; align)
    store.metadata[LLVM.MD_tbaa] = tbaa_tags(p.gc).gcframe
    # The C++ builds these in separate store arguments, whose evaluation order varies
    # between compilers. Either order is valid: the load and address are independent.
    prev_addr = inbounds_gep!(builder, p.gc.T_prjlvalue, gcframe, [ConstantInt(T_int32, 1)],
                              "frame.prev")
    prev = load!(builder, T_ptr, p.pgcstack, "task.gcstack"; align)
    store = store!(builder, prev, prev_addr; align)
    store.metadata[LLVM.MD_tbaa] = tbaa_tags(p.gc).gcframe
    store!(builder, gcframe, p.pgcstack; align)
    erase!(target)
end

# `julia.pop_gc_frame(frame)`: restore the task's GC stack
function lower_pop_gc_frame!(p::FinalLowerGC, target::Instruction)
    builder = p.builder
    gcframe = target.arguments[1]
    align = pointer_align(p.gc)
    position_for!(p, target)
    prev_addr = inbounds_gep!(builder, p.gc.T_prjlvalue, gcframe,
                              [ConstantInt(LLVM.Int32Type(), 1)])
    prev = load!(builder, p.gc.T_prjlvalue, prev_addr, "frame.prev"; align)
    prev.metadata[LLVM.MD_tbaa] = tbaa_tags(p.gc).gcframe
    store = store!(builder, prev, p.pgcstack; align)
    store.metadata[LLVM.MD_tbaa] = tbaa_tags(p.gc).gcframe
    erase!(target)
end

# `julia.get_gc_frame_slot(frame, i)`: the address of a root, after the header
function lower_get_gc_frame_slot!(p::FinalLowerGC, target::Instruction)
    builder = p.builder
    gcframe, index = target.arguments
    position_for!(p, target)
    # Julia 1.15 requires a constant index; the GEP over pointers serves any other
    gep = if p.adopted.frame_slot_bytes && index isa LLVM.ConstantInt
        # InstCombine's canonical form: it would requeue the frame for each GEP it rewrites
        offset = (convert(UInt64, index) + GC_FRAME_HEADER_SLOTS) * pointer_size(p.gc)
        T_index = index_type(p.gc.dl, pointer_addrspace(gcframe))
        gep = inbounds_gep!(builder, LLVM.Int8Type(), gcframe, [ConstantInt(T_index, offset)])
        gep isa LLVM.GetElementPtrInst && LLVM.version() >= v"19" && (gep.nuw = true)
        gep
    else
        index = add!(builder, index, ConstantInt(LLVM.Int32Type(), GC_FRAME_HEADER_SLOTS))
        inbounds_gep!(builder, p.gc.T_prjlvalue, gcframe, [index])
    end
    take_name!(gep, target)
    replace_uses!(target, gep)
    erase!(target)
end

has_reset_region(inst::Instruction) = haskey(inst.metadata, "julia.reset_region")

# `julia.queue_gc_root(v)`: the runtime's function, called in place
function lower_queue_gc_root!(p::FinalLowerGC, target::Instruction)
    # from Julia 1.15 on, the call may run with a cancellation reset region published
    callee = p.dialect.gc_alloc_reset_safe && has_reset_region(target) ?
        p.runtime[:gc_queue_root_reset_safe] : p.runtime[:gc_queue_root]
    target.called_type == callee.function_type ||
        throw(DeclarationError(LLVM.name(callee), string(target.called_type),
                               string(callee.function_type)))
    target.called_function = callee
end

# `julia.safepoint(page)`: a volatile load of the safepoint page, which the runtime
# protects to stop the thread
function lower_safepoint!(p::FinalLowerGC, target::Instruction)
    position_for!(p, target)
    load!(p.builder, p.gc.T_size, target.arguments[1]; volatile=true)
    erase!(target)
end

# `julia.gc_alloc_bytes(ptls, size[, tag])`: allocate from the pool of the size class of a
# constant size, as a big object, or of a dynamic size
function lower_gc_alloc_bytes!(p::FinalLowerGC, target::Instruction)
    builder = p.builder
    dialect = p.dialect
    position_for!(p, target)
    args = collect(target.arguments)
    ptls, size = args[1], args[2]
    tag = dialect.gc_alloc_bytes_tag ? Value[args[3]] : Value[]
    # from Julia 1.15 on, the allocation may run with a cancellation reset region published
    reset_safe = dialect.gc_alloc_reset_safe && has_reset_region(target)
    runtime(which) = p.runtime[reset_safe ? Symbol(which, :_reset_safe) : which]
    deref = UInt64(0)
    if size isa LLVM.ConstantInt
        sz = convert(UInt64, size)
        class = gc_pool_class(dialect, sz)
        if class === nothing
            callee = runtime(:gc_big_alloc)
            call_args = Value[ptls, ConstantInt(p.gc.T_size, sz + pointer_size(p.gc)), tag...]
        else
            offset, osize = class
            callee = runtime(:gc_small_alloc)
            call_args = Value[ptls, ConstantInt(LLVM.Int32Type(), offset),
                              ConstantInt(LLVM.Int32Type(), osize), tag...]
        end
        # the object's size (Julia 1.11, adopted for 1.10, which claims the size of the
        # pool's objects, or that of a big object's allocation, past the object's start)
        deref = sz
    else
        # the typed allocation function doesn't count the type tag in the size
        callee = runtime(:gc_alloc_typed)
        tag_arg = isempty(tag) ? LLVM.null(LLVM.PointerType(AS_GENERIC)) : tag[1]
        call_args = Value[ptls, intcast!(builder, size, p.gc.T_size; signed=false), tag_arg]
        deref = UInt64(pointer_size(p.gc))
    end
    new_call = call!(builder, callee.function_type, callee, call_args)
    copy_attribute_list!(new_call, callee)
    if dialect.gc_alloc_bytes_tag
        align = max(something(ret_align(target), 1), pointer_align(p.gc))
        push!(new_call.return_attributes, EnumAttribute("align", align))
    end
    deref > 0 && push!(new_call.return_attributes, EnumAttribute("dereferenceable", deref))
    take_name!(new_call, target)
    replace_uses!(target, new_call)
    erase!(target)
end

# the children of a write barrier that need one: not the null pointers (a field that is
# cleared)
barrier_children(p::FinalLowerGC, call::Instruction) =
    filter(child -> !(strip_pointer_casts(child) isa LLVM.PointerNull),
           write_barrier_children(p.fns, call))

# a write barrier (Julia 1.14 and later), the stock GC's: like Julia 1.13's in
# LateLowerGCFrame (from 1.14.0-beta2 on with the levels of permanent objects), without
# the children that are null (a field that is cleared)
function lower_write_barrier!(p::FinalLowerGC, target::Instruction)
    parent = target.arguments[1]
    children = barrier_children(p, target)
    isempty(children) && return
    p.cfg_modified = true
    queue_root = emit_write_barrier!(p.gc, target, parent, children,
                                     p.dialect.gc_final_barrier)
    # the slow path runs in the barrier's cancellation reset region, if any
    if p.dialect.gc_alloc_reset_safe
        reset_region = get(target.metadata, "julia.reset_region", nothing)
        reset_region === nothing || (queue_root.metadata["julia.reset_region"] = reset_region)
    end
end


## the pass

function_gcstack(p::FinalLowerGC, f::LLVM.Function) =
    get_pgcstack(p.dialect, f, get(p.mod.functions, "julia.get_pgcstack", nothing),
                 get(p.mod.functions, "julia.get_pgcstack_or_new", nothing))

# Lower the intrinsics in one function. Returns `:skipped` (no GC stack, or no GC intrinsic
# in the module), `:changed`, or `:cfg_changed` (blocks were split for write barriers).
# `declare` declares the runtime functions first, unless the module pass of Julia 1.10 did
# for the whole module.
function final_lower_gc_function!(p::FinalLowerGC, f::LLVM.Function; declare::Bool)
    dialect = p.dialect
    mod = p.mod
    p.pgcstack = function_gcstack(p, f)
    p.pgcstack === nothing && return :skipped
    p.adopted.skip_unused && !should_run_final_gc(p) && return :skipped
    if declare
        check_declarations(p, (f,))
        declare_runtime_functions!(p)
    end
    p.cfg_modified = false

    lookup(name) = get(mod.functions, name, nothing)
    if dialect.gc_barrier_lowering === :deferred
        # Julia 1.14 lowers allocations and write barriers first, as barriers split
        # blocks and may add `julia.queue_gc_root` calls
        alloc_bytes = lookup("julia.gc_alloc_bytes")
        barriers = filter(!isnothing, lookup.(dialect.write_barriers))
        allocs, write_barriers = Instruction[], Instruction[]
        for bb in f.blocks, inst in bb.instructions
            inst isa LLVM.CallInst || continue
            callee = inst.called_operand
            any(b -> b == callee, barriers) && push!(write_barriers, inst)
            is_fn(alloc_bytes, callee) && push!(allocs, inst)
        end
        foreach(call -> lower_gc_alloc_bytes!(p, call), allocs)
        for call in write_barriers
            lower_write_barrier!(p, call)
            erase!(call)
        end
    end

    new_gc_frame = lookup("julia.new_gc_frame")
    get_gc_frame_slot = lookup("julia.get_gc_frame_slot")
    push_gc_frame = lookup("julia.push_gc_frame")
    pop_gc_frame = lookup("julia.pop_gc_frame")
    gc_alloc_bytes = dialect.gc_barrier_lowering === :deferred ? nothing :
                     lookup("julia.gc_alloc_bytes")
    queue_gc_root = lookup("julia.queue_gc_root")
    safepoint = lookup("julia.safepoint")
    for bb in collect(f.blocks), inst in collect(bb.instructions)
        inst isa LLVM.CallInst || continue
        callee = inst.called_operand
        if is_fn(new_gc_frame, callee)
            lower_new_gc_frame!(p, inst)
        elseif is_fn(get_gc_frame_slot, callee)
            lower_get_gc_frame_slot!(p, inst)
        elseif is_fn(push_gc_frame, callee)
            lower_push_gc_frame!(p, inst)
        elseif is_fn(pop_gc_frame, callee)
            lower_pop_gc_frame!(p, inst)
        elseif is_fn(gc_alloc_bytes, callee)
            lower_gc_alloc_bytes!(p, inst)
        elseif is_fn(queue_gc_root, callee)
            lower_queue_gc_root!(p, inst)
        elseif is_fn(safepoint, callee)
            lower_safepoint!(p, inst)
        end
    end
    return p.cfg_modified ? :cfg_changed : :changed
end

final_lower_gc_preserved(result::Symbol) =
    result === :skipped ? PreservedAnalyses(AllAnalyses) :
    result === :changed ? PreservedAnalyses(CFGAnalyses) : PreservedAnalyses()

# the function pass (Julia 1.11 and later; on Julia 1.10's IR, it declares the runtime
# functions in the functions it lowers, like later versions)
function final_lower_gc!(f::LLVM.Function, am, opts::PassOptions)
    @dispose builder=IRBuilder() begin
        p = FinalLowerGC(opts, LLVM.parent(f), builder)
        return final_lower_gc_preserved(final_lower_gc_function!(p, f; declare=true))
    end
end

# the module pass (Julia 1.10; on later versions, the function pass on every function)
function final_lower_gc_module!(mod::LLVM.Module, am, opts::PassOptions)
    dialect = opts.dialect
    @dispose builder=IRBuilder() begin
        p = FinalLowerGC(opts, mod, builder)
        functions = [f for f in mod.functions if !isdeclaration(f)]
        # the functions with a GC stack are lowered (or skipped as a whole, with
        # `skip_unused`); check them all before lowering the first
        lowered = filter(f -> function_gcstack(p, f) !== nothing, functions)
        if dialect.gc_final_module || !isempty(lowered) &&
                (!p.adopted.skip_unused || should_run_final_gc(p))
            check_declarations(p, lowered)
        end
        if dialect.gc_final_module
            # Julia 1.10 declares the runtime functions in every module, and keeps them
            # from being removed while it runs (`doInitialization`, `doFinalization`)
            declared = declare_runtime_functions!(p)
            added = setdiff(declared, mod.compiler_used)
            union!(mod.compiler_used, added)
            for f in functions
                final_lower_gc_function!(p, f; declare=false)
            end
            setdiff!(mod.compiler_used, added)
            return PreservedAnalyses(CFGAnalyses)
        end
        results = [final_lower_gc_function!(p, f; declare=true) for f in functions]
        return :cfg_changed in results ? PreservedAnalyses() :
               :changed in results ? PreservedAnalyses(CFGAnalyses) :
               PreservedAnalyses(AllAnalyses)
    end
end

const FINAL_LOWER_GC_OPTIONS = map(d -> option(Bool, d; text=false), FINAL_LOWER_GC_ADOPTED)
const FINAL_LOWER_GC_MODULE = define_pass("jl-final-lower-gc", :module,
                                          final_lower_gc_module!;
                                          required=true, options=FINAL_LOWER_GC_OPTIONS,
                                          cpp_name="FinalLowerGC")
const FINAL_LOWER_GC_FUNCTION = define_pass("jl-final-lower-gc", :function,
                                            final_lower_gc!;
                                            required=true, options=FINAL_LOWER_GC_OPTIONS,
                                            cpp_name="FinalLowerGC")

"""
    JuliaIR.FinalLowerGCPass(; ports=nothing, kind=:auto, skip_unused=true,
                               debugloc_next=false, frame_slot_bytes=true)

Julia's final GC lowering (`jl-final-lower-gc` in a pipeline, `FinalLowerGC` in Julia's
pipelines): lowers the GC frame intrinsics that LateLowerGCFrame emits, allocations,
root queuing and safepoints to code for Julia's runtime, and from Julia 1.14 on also the
write barriers. See the documentation for what it does on each Julia version.

The pass is both a module pass and a function pass; `kind` selects one (`:module`,
`:function`), by default the one of the running Julia's pipeline (a module pass on Julia
1.10, a function pass later). Julia's C++ pass only has that kind.

Allocations of a constant size are lowered to the pool of their size class in the running
Julia's GC (see [`JuliaIR.gc_pool_class`](@ref)).

The port applies improvements of later Julia versions to the IR of every version (see the
documentation). Each has a keyword-only option of the port, which only exists to compare
the port with the C++ pass of the versions without it, not for use:

- `skip_unused=true`: the functions of a module in which no GC intrinsic has a use are
  skipped, so that the runtime functions aren't declared (JuliaLang/julia#57380; from
  Julia 1.13 on);
- `debugloc_next=false`: the frame's allocation and push are inserted at the intrinsics
  that they replace, with their debug location (JuliaLang/julia#50741; from Julia 1.11
  on), rather than after them with the debug location of the next instruction;
- `frame_slot_bytes=true`: frame slots are addressed with byte offsets (`getelementptr
  inbounds nuw i8`, without `nuw` before LLVM 19) rather than with indices of pointers
  (JuliaLang/julia#65275; from Julia 1.15 on).

See [`JuliaIR.Pass`](@ref) for `ports`, which selects this package's port or Julia's
C++ pass.
"""
function FinalLowerGCPass(; ports::Union{Nothing,Bool}=nothing, kind::Symbol=:auto,
                          kwargs...)
    if kind === :auto
        module_pass = use_ports(ports) ? Dialect(VERSION).gc_final_module :
                                         cpp_available(FINAL_LOWER_GC_MODULE)
        kind = module_pass ? :module : :function
    end
    kind in (:module, :function) ||
        throw(ArgumentError("invalid kind $kind; expected :module, :function or :auto"))
    return make_pass(kind === :module ? FINAL_LOWER_GC_MODULE : FINAL_LOWER_GC_FUNCTION,
                     ports; kwargs...)
end
