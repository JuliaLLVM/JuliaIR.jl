# The layout and calling convention of the LLVM types that Julia's code generator lowers
# Julia types to, which `LLVM.Interop` provides (`convert(LLVMType, T)`, `isboxed`,
# `isghosttype`). The calling-convention queries port those of Julia's src/codegen.cpp
# (`deserves_stack` and friends). See docs/src/type_lowering.md.


## facts about the running Julia

# Julia's `GenericMemory` (1.11 and later) changed how the runtime reports layouts, see
# `datatype_layout`.
const HAS_MEMORY = isdefined(Core, :GenericMemory)

# `MAX_ALIGN` (Julia's src/julia_internal.h, src/julia.h before 1.12), the largest
# alignment Julia gives a primitive type, which caps the integers that represent inline
# unions. Julia aligns a primitive type to its size rounded up to a power of two, capped at
# `MAX_ALIGN`; the only other rule, 4-byte alignment of 8-byte types on 32-bit x86 outside
# Windows, doesn't apply to a 32-byte type. So the alignment of a 256-bit primitive is
# `MAX_ALIGN`, as long as that is at most 32 bytes (it is at most 16 on every platform and
# version).
primitive type MaxAlignProbe 256 end
max_align() = Base.datatype_alignment(MaxAlignProbe)

# the layout the runtime computed for `T` (`T->layout`), or `nothing`
function own_layout(T::DataType)
    T.layout == C_NULL && return nothing
    return unsafe_load(Ptr{Base.DataTypeLayout}(T.layout))
end

# `jl_is_layout_opaque`: a layout without fields that the runtime still knows to contain
# references (`String`, `Symbol`, `Memory`, Julia 1.10's `Array`)
is_opaque(L::Base.DataTypeLayout) = L.nfields == 0 && L.npointers > 0

# `jl_datatype_layout`: from Julia 1.11 on, a type without a layout or with an opaque one
# reports the layout of its type constructor's body instead (that of `GenericMemory`'s
# fields, for `Memory{T}`)
function datatype_layout(T::DataType)
    L = own_layout(T)
    if HAS_MEMORY && (L === nothing || is_opaque(L))
        W = Base.unwrap_unionall(T.name.wrapper)
        L = W isa DataType ? own_layout(W) : nothing
    end
    L === nothing && throw(ArgumentError("type $T has no layout"))
    return L
end
datatype_size(T::DataType) = Int(datatype_layout(T).size)

# the kinds: the types of types (`jl_is_kind`)
const KINDS = (DataType, Union, UnionAll, Core.TypeofBottom,
               (@static isdefined(Core, :TypeEq) ? (Core.TypeEq, Core.TypeEgal) : ())...)
is_kind(@nospecialize(T)) = any(K -> K === T, KINDS)

# `jl_is_concrete_immutable`
is_concrete_immutable(@nospecialize(T), d::Dialect) =
    T isa DataType && !ismutabletype(T) && isconcretetype(T) &&
    !(d.boxes_kinds && is_kind(T))

is_vecelement_type(@nospecialize(T)) = T isa DataType && T.name === Base.typename(VecElement)

const DIALECT = Dialect(VERSION)

# The elements that Julia's code generator lowers an inline union field of `fieldsize`
# bytes to: integers sized to the union's alignment (at most `MAX_ALIGN`) covering its
# data, preceded by an alignment marker (`[0 x <al x i8>]`) when that alignment exceeds
# `MAX_ALIGN`, then the selector byte. Returns the number of elements, and the index of
# the first data element among them.
function union_field_elements(@nospecialize(U), fieldsize::Int)
    fsz1 = fieldsize - 1
    fsz1 > 0 || return 1, 1
    _, _, al = Base.uniontype_layout(U)
    marker = al > max_align()
    al = min(al, max_align())
    return marker + div(fsz1, al) + rem(fsz1, al) + 1, marker + 1
end


## calling convention

"""
    JuliaIR.deserves_stack(T)::Bool

Whether Julia's code generator keeps values of type `T` unboxed, passing arguments and
returning results of that type by value (or by reference to a stack copy) rather than as
boxed objects: concrete immutable types that are singletons or can be stored inline. A
port of `deserves_stack` in Julia's src/codegen.cpp.
"""
function deserves_stack(@nospecialize(T))
    is_concrete_immutable(T, DIALECT) || return false
    # `jl_is_datatype_singleton` and `jl_datatype_isinlinealloc(T, 0)`, which is what
    # `Base.allocatedinline` asks the runtime for a `DataType`
    return Base.issingletontype(T) || Base.allocatedinline(T)
end

"""
    JuliaIR.deserves_argbox(T)::Bool

Whether functions that Julia compiles receive arguments of type `T` boxed (as
`ptr addrspace(10)`): `!deserves_stack(T)`. This differs from whether Julia's code
generator lowers `T` to a box (`LLVM.Interop.isboxed`): a struct with a reference field
that can be left undefined is lowered unboxed, but passed boxed. Julia omits arguments of
types without data, and before Julia 1.14 those of a constant type like `Type{Int}`, which
are boxed by this definition.
"""
deserves_argbox(@nospecialize(T)) = !deserves_stack(T)

"""
    JuliaIR.deserves_retbox(T)::Bool

Whether functions that Julia compiles return values of type `T` boxed:
`!deserves_stack(T)`. Julia only asks this for return types that are neither `Union{}`,
singletons nor unions: a union of types of which some are unboxed is returned as a
selector byte, with the data (if any) in a buffer that the caller provides.
"""
deserves_retbox(@nospecialize(T)) = deserves_argbox(T)

"""
    JuliaIR.deserves_sret(T, llvmT::LLVMType)::Bool

Whether a function that returns an unboxed `T`, lowered to `llvmT`, returns it through a
pointer argument (`sret`): values larger than a pointer that are neither floating-point
nor vector values.
"""
deserves_sret(@nospecialize(T), @nospecialize(llvmT::LLVMType)) =
    datatype_size(T) > sizeof(Ptr{Cvoid}) &&
    !(llvmT isa LLVM.FloatingPointType) && !(llvmT isa LLVM.VectorType)


## layout check

"""
    JuliaIR.LayoutDivergence

A difference between the layout of a Julia type and the layout of the LLVM type it is
lowered to, under some data layout, as found by [`JuliaIR.check_layout`](@ref).

- `path`: where in the type, e.g. `"I128.b"`;
- `property`: `:size` (the bytes a value occupies, `sizeof`, which must cover the bytes
  LLVM stores and fit in what it allocates; the value given for LLVM is the bound that is
  violated), `:allocation_size` (the distance between consecutive values in an array:
  `sizeof` rounded up to the alignment vs. LLVM's allocation size), `:alignment`,
  `:offset` (of a field, or of the selector byte of an inline union), or `:pointer_size`
  (of a reference);
- `julia` and `llvm`: the two values, in bytes.
"""
struct LayoutDivergence
    path::String
    property::Symbol
    julia::Int
    llvm::Int
end

Base.show(io::IO, d::LayoutDivergence) =
    print(io, d.path, ": ", d.property, " ", d.julia, " in Julia, ", d.llvm, " in LLVM")

"""
    JuliaIR.check_layout(T, dl::LLVM.DataLayout)::Vector{JuliaIR.LayoutDivergence}

Compare the layout the running Julia uses for values of type `T` with the layout that the
data layout `dl` gives the LLVM type `T` is lowered to (`convert(LLVMType, T)` of
`LLVM.Interop`, in the active context), and return the differences: the size, allocation
size and alignment of `T`, and the offset of every field that occupies memory, with the
size and alignment of the field's value (recursively for inline fields). An empty result
means that code generated for `dl` addresses values of type `T` like Julia does.

Julia's code generator maps field byte offsets onto LLVM type elements. A divergence
can therefore make field accesses or array strides incorrect unless the consumer adapts
the representation. The lowering itself never consults a data layout; this is a
diagnostic. The tests check agreement with the running Julia's data layout and known
differences for GPU targets.
"""
function check_layout(@nospecialize(T::Type), dl::DataLayout)
    out = LayoutDivergence[]
    if Interop.isboxed(T)
        check_pointer!(out, string(T), dl)
    else
        check_value!(out, string(T), T, convert(LLVMType, T), dl)
    end
    return out
end

compare!(out, path, property, julia, llvm) =
    julia == llvm || push!(out, LayoutDivergence(path, property, julia, llvm))

check_pointer!(out, path, dl) =
    compare!(out, path, :pointer_size, sizeof(Ptr{Cvoid}), LLVM.pointersize(dl, 10))

# a value of type `T` stored inline as `lty`, at the top or in a field: its size and
# alignment, and the layout of its fields
function check_value!(out, path, @nospecialize(T), @nospecialize(lty::LLVMType), dl)
    Interop.isghosttype(lty) && return
    jsize = datatype_size(T)
    jalign = Base.datatype_alignment(T)
    # Julia's size can include padding that LLVM doesn't store (`<3 x float>`) or
    # allocate (odd-size primitives before Julia 1.14), but must cover what LLVM
    # stores and fit in what it allocates
    store, alloc = storage_size(dl, lty), abi_size(dl, lty)
    jsize < store && compare!(out, path, :size, jsize, store)
    jsize > alloc && compare!(out, path, :size, jsize, alloc)
    compare!(out, path, :allocation_size, cld(jsize, jalign) * jalign, alloc)
    compare!(out, path, :alignment, jalign, abi_alignment(dl, lty))
    T isa DataType && !isprimitivetype(T) && fieldcount(T) > 0 || return
    if is_vecelement_type(T) && !(fieldtype(T, 1) isa Union)
        check_field!(out, path, T, 1, lty, dl)
    elseif lty isa ArrayType || lty isa VectorType
        check_sequence_fields!(out, path, T, lty, dl)
    elseif lty isa StructType
        check_struct_fields!(out, path, T, lty, dl)
    end
    return
end

# a field of `T` stored as an element of type `E`: a reference, or an inline value
function check_field!(out, path, T::DataType, i::Int, @nospecialize(E::LLVMType), dl)
    fpath = string(path, ".", fieldname(T, i))
    if Base.DataTypeFieldDesc(T)[i].isptr
        check_pointer!(out, fpath, dl)
    else
        check_value!(out, fpath, fieldtype(T, i), E, dl)
    end
end

# fields lowered to the elements of an array or vector, one each. The elements of an
# array are as far apart as their allocation size; the lanes of a vector are packed, and
# have no alignment or allocation size of their own, only an offset and a width.
function check_sequence_fields!(out, path, T::DataType, lty, dl)
    E = lty.element_type
    vector = lty isa VectorType
    stride = vector ? storage_size(dl, E) : abi_size(dl, E)
    for i in 1:fieldcount(T)
        fpath = string(path, ".", fieldname(T, i))
        compare!(out, fpath, :offset, fieldoffset(T, i), (i - 1) * stride)
        if vector
            compare!(out, fpath, :size, datatype_size(fieldtype(T, i)), stride)
        else
            check_field!(out, path, T, i, E, dl)
        end
    end
end

# fields lowered to the elements of a struct: fields without data are dropped, an
# inline union takes several elements
function check_struct_fields!(out, path, T::DataType, lty, dl)
    idx = 1     # the element of the field
    desc = Base.DataTypeFieldDesc(T)
    for i in 1:fieldcount(T)
        fpath = string(path, ".", fieldname(T, i))
        F = fieldtype(T, i)
        fd = desc[i]
        offset = Int(fd.offset)
        if !fd.isptr && F isa Union
            # the data (after an alignment marker, if any), then the selector byte
            n, data = union_field_elements(F, Int(fd.size))
            if n > data
                compare!(out, fpath, :offset, offset, LLVM.offsetof(dl, lty, idx + data - 1))
            end
            compare!(out, string(fpath, " (selector)"), :offset, offset + Int(fd.size) - 1,
                     LLVM.offsetof(dl, lty, idx + n - 1))
            idx += n
        elseif fd.isptr || fd.size > 0
            # (inline fields without data are dropped)
            compare!(out, fpath, :offset, offset, LLVM.offsetof(dl, lty, idx))
            check_field!(out, path, T, i, lty.elements[idx], dl)
            idx += 1
        end
    end
end
