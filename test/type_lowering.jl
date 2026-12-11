using LLVM, LLVM.IR, InteractiveUtils

# Types whose lowering exercises every rule, with the definitions they need.
module LoweringCorpus
    struct Pad; a::Int8; b::Int64; c::Int16; end
    struct WithRef; a::Int; s::String; end
    struct WithUnion; a::Int8; u::Union{Int32,Nothing}; end
    struct WithUnion2; u::Union{Int128,Int8}; end
    struct I128; a::Int8; b::Int128; end
    struct Inner; a::Int32; b::Int8; end
    struct Outer; x::Inner; y::Int8; end
    struct Ghost end
    struct WithGhost; a::Int; g::Ghost; b::Float32; end
    struct AllGhost; a::Ghost; b::Nothing; end
    primitive type P24 24 end
    primitive type P128 128 end
    primitive type P256 256 end
    mutable struct Mut; x::Int; end
    struct HasMut; m::Mut; i::Int; end
    struct Hetero; a::Int32; b::Int32; end
    struct VE8; v::NTuple{8,VecElement{Float32}}; end
    struct UHi; a::Int8; u::Union{NTuple{8,VecElement{Float32}},Nothing}; end
    struct Uninit; x::Int; y::String; Uninit(x) = new(x); end
    struct AbsField; x::Integer; y::Int8; end
    struct U3; a::Union{Int16,Int8,Nothing}; b::Union{Float64,Int32}; end
    struct UGhosts; a::Union{Nothing,Missing}; end
    struct UGhostInt; a::Int32; u::Union{Ghost,Int8}; end
    struct NestedPad; a::Int8; t::Tuple{Int8,Int32}; c::Int8; end
    struct WithLP; a::Int8; p::Core.LLVMPtr{Float32,5}; end
    struct WithLP3; a::Int8; p::Core.LLVMPtr{Float32,3}; end
    struct PaddedLP3; p::Core.LLVMPtr{Int8,3}; x::Int64; end
    struct WithPtr; a::Int8; p::Ptr{Int}; end
    struct BoolPair; a::Bool; b::Bool; end
    struct VEU; v::VecElement{Union{Int8,Nothing}}; end
    struct P24Pair; a::P24; b::P24; end
    mutable struct MutUnion; u::Union{Int,Nothing}; end
    mutable struct WithAtomic; @atomic x::Int; end
    struct HasAtomicInline; a::Int; end

    const TYPES = Any[
        Bool, Int8, UInt16, Char, Int32, Int64, Int128, UInt128, Float16, Float32, Float64,
        P24, P128, P256, Ptr{Int}, Ptr{Cvoid}, Core.LLVMPtr{Int8,3}, Core.LLVMPtr{Float32,1},
        Nothing, Ghost, AllGhost, Union{}, Core.TypeofBottom, Type{Union{}}, Type{Int},
        DataType, Union, UnionAll, typeof(Type{Int}),
        Tuple{}, Tuple{Int,Int}, NTuple{4,Float32}, NTuple{2,Bool}, Tuple{Bool,Int8},
        NTuple{3,VecElement{Float32}}, NTuple{4,VecElement{Int8}}, NTuple{3,VecElement{Bool}},
        NTuple{2,VecElement{P24}}, NTuple{8,VecElement{Float32}}, VecElement{Float64},
        VecElement{Tuple{Int,Int}}, VecElement{String}, VEU, Tuple{Int8,Int64}, Tuple{Int,Nothing},
        Tuple{Int,Tuple{}}, Tuple{Tuple{},Int8,Nothing}, NTuple{2,Ptr{Int}},
        Pad, WithRef, WithUnion, WithUnion2, I128, Outer, WithGhost, Mut, HasMut, Hetero, VE8,
        UHi, Uninit, AbsField, U3, UGhosts, UGhostInt, NestedPad, WithLP, WithLP3, PaddedLP3, WithPtr,
        BoolPair, P24Pair, MutUnion, Tuple{String,Int}, Tuple{Symbol,Symbol},
        Tuple{Union{Nothing,String},Int}, Any, Int, Integer, Union{Int,Nothing},
        Base.RefValue{Int}, ComplexF64, Complex{Bool}, Some{Int}, Some{Nothing}, String, Symbol,
        Vector{Int}, Vector, Tuple{Vararg{Int}}, Base.Fix1{typeof(+),Int},
        NamedTuple{(:a,:b),Tuple{Int8,Float64}}, Tuple{Float16,Float16}, Tuple{Char,Char},
        Tuple{Int32,Float32}, Core.SimpleVector, Module, Task, WithAtomic,
    ]
    if isdefined(Core, :GenericMemory)
        append!(TYPES, [Memory{Int}, Memory{Nothing}, MemoryRef{Int}, MemoryRef{Any},
                        MemoryRef{String}, MemoryRef{Union{Int,Nothing}}, MemoryRef{Nothing},
                        Core.GenericMemoryRef{:atomic,Int,Core.CPU},
                        Core.GenericMemoryRef{:not_atomic,Tuple{Int,String},Core.CPU},
                        Tuple{MemoryRef{Int},Int}])
    end
    isdefined(Core, :BFloat16) && push!(TYPES, Core.BFloat16)
    if isdefined(Core, :bitsizeof)
        # odd-bit primitives (Julia 1.14 and later)
        @eval primitive type P7 7 end
        @eval primitive type P17 17 end
        @eval struct P7Pair; a::P7; b::Int8; end
        append!(TYPES, [P7, P17, P7Pair, NTuple{4,VecElement{P7}}])
    end
    if isdefined(Core, :TypeEq)
        # the kinds of `Type{T}` objects (Julia 1.14 and later)
        append!(TYPES, [Core.TypeEq, Core.TypeEgal, Core.TypeEgal{Int}])
    end
end

using .LoweringCorpus: TYPES

# the data layout of the running Julia's own modules
host_datalayout() =
    match(r"target datalayout = \"([^\"]*)\"",
          sprint(io -> code_llvm(io, identity, (Int,); dump_module=true, raw=true)))[1]

# the parsed module of a function as Julia generates it (without optimization)
function julia_module(f, types)
    ir = sprint(io -> code_llvm(io, f, types; dump_module=true, raw=true, optimize=false))
    return parse(LLVM.Module, ir)
end

@testset "type lowering" begin

# `check_layout` in a context with typed pointers, where the lowering of a type with
# pointers can only be rebuilt if Julia's LLVM uses typed pointers too
@testset "typed pointers" begin
    if LLVM.version() < v"17"
        @dispose ctx=Context(; opaque_pointers=false) begin
            # a box doesn't need to be rebuilt to check its layout
            dl = LLVM.DataLayout(host_datalayout())
            @test isempty(JuliaIR.check_layout(Any, dl))
            if Base.libllvm_version < v"17"
                @test isempty(JuliaIR.check_layout(LoweringCorpus.WithRef, dl))
            else
                @test_throws "typed pointers" JuliaIR.check_layout(LoweringCorpus.WithRef, dl)
            end
        end
    end
end

@noinline sink(x) = (Base.donotdelete(x); nothing)

# the parameters of `sink` compiled for an argument of type `T`, after the GC stack
function sink_parameters(@nospecialize(T))
    mod = julia_module(sink, (T,))
    f = only(f for f in mod.functions
             if startswith(f.name, "julia_sink") && !isdeclaration(f))
    params = collect(f.function_type.parameters)[2:end]
    dispose(mod)
    return params
end

# how the functions Julia compiles receive arguments: boxed (`ptr addrspace(10)`), by value
# or reference to a copy, or not at all (ghosts)
@testset "calling convention" begin
    @dispose ctx=Context(; opaque_pointers=true) begin
        for T in TYPES
            (T isa DataType && isconcretetype(T)) || T isa Union || continue
            # the argument (and for some aggregates, its roots)
            params = sink_parameters(T)
            lowered = convert(LLVMType, T; allow_boxed=true)
            if isempty(params)
                @test JuliaIR.deserves_stack(T)
                @test lowered isa LLVM.VoidType
            else
                # a tracked pointer is a box, or an unboxed value lowered to one
                # (`VecElement{String}`)
                arg = params[1]
                tracked = arg isa LLVM.PointerType && arg.addrspace == 10
                @test JuliaIR.deserves_argbox(T) ==
                      (tracked && (LLVM.Interop.isboxed(T) || lowered != arg))
                @test JuliaIR.deserves_retbox(T) == JuliaIR.deserves_argbox(T)
            end
        end

        # a constant type is boxed, but Julia omits the argument before 1.14 (which
        # passes it as a `Core.TypeEq` object)
        @test JuliaIR.deserves_argbox(Type{Int})
        params = sink_parameters(Type{Int})
        if isdefined(Core, :TypeEq)
            @test only(params) == LLVM.PointerType(10)
        else
            @test isempty(params)
        end
    end
    @test JuliaIR.deserves_argbox(LoweringCorpus.Uninit)
    @test !JuliaIR.deserves_argbox(LoweringCorpus.WithRef)

    @dispose ctx=Context(; opaque_pointers=true) begin
        Pad = LoweringCorpus.Pad
        @test JuliaIR.deserves_sret(Pad, convert(LLVMType, Pad))
        @test !JuliaIR.deserves_sret(Int, convert(LLVMType, Int))
        V = NTuple{4,VecElement{Float64}}
        @test !JuliaIR.deserves_sret(V, convert(LLVMType, V))
    end
end

# Julia's layout of each type against the layout LLVM gives its lowering under a data
# layout: identical for the running Julia's own, and known to differ for GPU targets
# (pinned here; see docs/src/type_lowering.md).
@testset "layout" begin
    gpu_datalayouts = (
        nvptx = "e-i64:64-i128:128-v16:16-v32:32-n16:32:64",
        amdgpu = "e-p:64:64-p1:64:64-p2:32:32-p3:32:32-p4:64:64-p5:32:32-p6:32:32-" *
                 "i64:64-v16:16-v24:32-v32:32-v48:64-v96:128-v192:256-v256:256-" *
                 "v512:512-v1024:1024-v2048:2048-n32:64-S32-A5-G1",
        air = "e-p:64:64:64-i1:8:8-i8:8:8-i16:16:16-i32:32:32-i64:64:64-f32:32:32-" *
              "f64:64:64-v16:16:16-v24:32:32-v32:32:32-v48:64:64-v64:64:64-v96:128:128-" *
              "v128:128:128-v192:256:256-v256:256:256-v512:512:512-v1024:1024:1024-n8:16:32",
        spirv = "e-i64:64-v16:16-v24:32-v32:32-v48:64-v96:128-v192:256-v256:256-" *
                "v512:512-v1024:1024-G1",
    )
    C = LoweringCorpus
    layout_types = filter(T -> T isa DataType && isconcretetype(T), TYPES)
    @dispose ctx=Context(; opaque_pointers=true) begin
        dl = LLVM.DataLayout(host_datalayout())
        for T in layout_types
            @test isempty(JuliaIR.check_layout(T, dl))
        end

        # (for 64-bit hosts: Julia's `LLVMPtr`s have the host's pointer size)
        if Sys.WORD_SIZE == 64
            # the divergences per target, as names of the types that diverge
            diverging(dl) = Set(string(T) for T in layout_types
                                if !isempty(JuliaIR.check_layout(T, LLVM.DataLayout(dl))))
            # Julia aligns `Int128` (and primitives of 16 bytes or more) to 16 bytes on
            # x86-64 from 1.12 on, and always on AArch64; NVPTX does too, the other GPU
            # targets don't
            int128 = ["Int128", "UInt128", string(C.I128), string(C.WithUnion2),
                      string(C.P128), string(C.P256)]
            julia_int128_16 = Base.datatype_alignment(Int128) == 16
            # with 8-byte alignment, the inline union of `WithUnion2` is lowered to 8-byte
            # integers, which NVPTX lays out like Julia
            @test diverging(gpu_datalayouts.nvptx) ==
                  Set(julia_int128_16 ? String[] : filter(!=(string(C.WithUnion2)), int128))

            # AMDGPU's local and private pointers are 4 bytes (Julia's `LLVMPtr`s 8)
            amdgpu_ptr = [string(Core.LLVMPtr{Int8,3}), string(C.WithLP), string(C.WithLP3),
                          string(C.PaddedLP3)]
            @test diverging(gpu_datalayouts.amdgpu) ==
                  Set(julia_int128_16 ? [int128; amdgpu_ptr] : amdgpu_ptr)
            @test diverging(gpu_datalayouts.air) == Set(julia_int128_16 ? int128 : String[])
            @test diverging(gpu_datalayouts.spirv) == Set(julia_int128_16 ? int128 : String[])

            divs = JuliaIR.check_layout(C.WithLP, LLVM.DataLayout(gpu_datalayouts.amdgpu))
            @test any(d -> d.path == "$(C.WithLP).p" && d.property === :offset &&
                           d.julia == 8 && d.llvm == 4, divs)

            # a field that is narrower in LLVM, hidden by padding
            divs = JuliaIR.check_layout(C.PaddedLP3, LLVM.DataLayout(gpu_datalayouts.amdgpu))
            @test any(d -> d.path == "$(C.PaddedLP3).p" && d.property === :size &&
                           d.julia == 8 && d.llvm == 4, divs)
            # the lanes of a vector are packed, whatever the alignment of their type
            for (V, dlstr) in ((NTuple{2,VecElement{Int64}}, "e-i64:128-v128:128"),
                               (NTuple{4,VecElement{Float32}}, "e-f32:64-v128:128"))
                @test isempty(JuliaIR.check_layout(V, LLVM.DataLayout(dlstr)))
            end
            # but have the width of their type
            V = NTuple{1,VecElement{Core.LLVMPtr{UInt8,3}}}
            @test any(d -> d.path == "$V.1" && d.property === :size && d.llvm == 4,
                      JuliaIR.check_layout(V, LLVM.DataLayout("e-p3:32:32-v32:64")))
            if isdefined(Core, :GenericMemoryRef)
                dl32 = LLVM.DataLayout("e-p:32:32-p10:64:64")
                divs = JuliaIR.check_layout(MemoryRef{Int}, dl32)
                @test any(d -> d.path == "$(MemoryRef{Int}).ptr_or_offset" &&
                               d.property === :size, divs)
            end
        end
    end
end

end
