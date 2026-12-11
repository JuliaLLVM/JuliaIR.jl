# jlopt: an `opt`-compatible driver for the passes of this package, so that lit tests
# written for `opt` (including Julia's own test/llvmpasses) can run them.

"""
    JuliaIR.JloptError(msg)

A usage error of [`JuliaIR.jlopt`](@ref), e.g. an unknown command-line option.
"""
struct JloptError <: Exception
    msg::String
end
Base.showerror(io::IO, e::JloptError) = print(io, "jlopt: ", e.msg)

# Julia's pass names in pipelines of the legacy pass manager (`opt -enable-new-pm=0
# -AllocOpt ...`, used by Julia 1.10's tests), and the kind of pass in the new one.
const LEGACY_PASSES = Dict(
    "AllocOpt" => :function,
    "CombineMulAdd" => :function,
    "CPUFeatures" => :module,
    "dce" => :function,
    "DemoteFloat16" => :function,
    "FinalLowerGC" => :module,
    "GCInvariantVerifier" => :function,
    "JuliaLICM" => :loop,
    "JuliaMultiVersioning" => :module,
    "LateLowerGCFrame" => :function,
    "LowerExcHandlers" => :function,
    "LowerPTLSPass" => :module,
    "LowerSIMDLoop" => :loop,
    "PropagateJuliaAddrspaces" => :function,
    "RemoveJuliaAddrspaces" => :module,
    "RemoveNI" => :module,
    "simplifycfg" => :function,
)

# translate a sequence of legacy pass names into a new pass manager pipeline, nesting
# function and loop passes the way the legacy pass manager runs them
function legacy_pipeline(names::Vector{String})
    elements = String[]
    fn = String[]      # pending function passes
    loop = String[]    # pending loop passes, run inside a function pass manager
    function flush_loop!()
        isempty(loop) || push!(fn, "loop(" * join(loop, ",") * ")")
        empty!(loop)
    end
    function flush_function!()
        flush_loop!()
        isempty(fn) || push!(elements, "function(" * join(fn, ",") * ")")
        empty!(fn)
    end
    for name in names
        kind = get(LEGACY_PASSES, name, nothing)
        kind === nothing && throw(JloptError("unknown legacy pass -$name"))
        if kind === :module
            flush_function!()
            push!(elements, name)
        elseif kind === :function
            flush_loop!()
            push!(fn, name)
        else
            push!(loop, name)
        end
    end
    flush_function!()
    return join(elements, ",")
end

# replace the names of Julia's C++ passes that this package ports by the names of the
# ports, keeping their options (`GCInvariantVerifier<strong>` -> `jl-...<strong>`)
function map_pipeline(pipeline::AbstractString, mapping::Dict{String,String})
    return replace(pipeline, r"<[^>]*>|[A-Za-z0-9_.-]+" => function (name)
        get(mapping, name, name)
    end)
end

# LLVM nests a pipeline whose first pass is a function pass in `function(...)`. Julia's
# FinalLowerGC is one from Julia 1.11 on, but its port is also a module pass, which LLVM
# picks at the top level: nest such a pipeline explicitly, so that the passes after it
# still parse as function passes.
function nest_pipeline(pipeline::AbstractString, dialect::Dialect)
    m = match(r"^[A-Za-z0-9_.-]+", pipeline)
    if m !== nothing && m.match == "FinalLowerGC" && !dialect.gc_final_module
        return "function($pipeline)"
    end
    return pipeline
end

cpp_mapping() = Dict(def.cpp_name => def.name for def in PASSES if !isempty(def.cpp_name))

# the pipeline that runs the ports in place of Julia's C++ passes and pipeline
port_pipeline(pipeline::AbstractString) =
    map_pipeline(nest_pipeline(expand_julia_pipeline(pipeline; ports=true),
                               Dialect(VERSION)),
                 cpp_mapping())

# raise an error that `opt` would report as a crash, for `not --crash` tests
struct FatalPassError <: Exception
    ex::Any
end

# LLVM's own command-line options that tests use, which are passed on to LLVM. They are
# process-wide, so they also affect later runs of `jlopt` in the same process.
const LLVM_OPTIONS = r"^--?(verify-memoryssa|print-before-all|print-after-all|print-(before|after)=[\w-]+|force-vector-width=\d+|print-module-scope)$"

# whether a `jlopt` call in this process has set LLVM options, which stay set
const LLVM_OPTIONS_SET = Ref(false)

Base.@kwdef mutable struct JloptOptions
    pipeline::Union{Nothing,String} = nothing
    legacy::Vector{String} = String[]
    new_pm::Bool = true
    text::Bool = false
    output::String = "-"
    input::Union{Nothing,String} = nothing
    triple::Union{Nothing,String} = nothing
    cpu::Union{Nothing,String} = nothing
    features::Union{Nothing,String} = nothing
    llvm_options::Vector{String} = String[]
end

const JLOPT_USAGE = """
    usage: jlopt [options] [input]

    Runs a pipeline of LLVM passes, including the passes of JuliaIR, on the module in
    `input` (textual IR or bitcode; `-` or nothing for stdin), like LLVM's `opt`. The
    names of Julia's C++ passes that JuliaIR ports are replaced by the ports', and
    Julia's pipeline (`julia<level=N;...>`) by JuliaIR's rebuilt one.

      -passes=PIPELINE, --passes=PIPELINE, -p PIPELINE
                                the pipeline, in the syntax of the new pass manager
      -S                        write textual IR instead of bitcode
      -o FILE                   write the output to FILE (default: stdout)
      -mtriple=TRIPLE           override the module's target triple
      -mcpu=CPU, -mattr=FEATURES
                                the CPU and features (e.g. +avx2,-fma) of the target
                                machine, as in opt (`-mcpu=native` is the host's CPU,
                                with its features); also the target that CPUFeatures
                                (jl-cpu-features) folds for (which, unlike Julia's C++
                                pass by name in opt, then uses them)
      -verify-memoryssa, -print-before=PASS, -print-after=PASS, -print-before-all,
      -print-after-all, -print-module-scope, -force-vector-width=N
                                LLVM options, set for the whole process
      -enable-new-pm=0, -PASS   run the passes in a legacy pass manager pipeline
                                (translated into the new pass manager's syntax)
      --opaque-pointers=1       accepted; =0 is an error (opaque pointers only)
      --load-pass-plugin=libjulia-codegen*, -load libjulia-codegen*
                                accepted and ignored: Julia's passes are always available
                                when running on Julia's LLVM

    JuliaIR's passes process IR of the running Julia's version. Passes that need facts
    about the Julia runtime (e.g. the size of an exception handler) take the running
    Julia's unless the pipeline gives them.
    """

function parse_jlopt_args(args::Vector{String})
    opts = JloptOptions()
    i = 1
    # the next argument, as the value of option `arg`
    function value!(arg)
        i += 1
        i <= length(args) || throw(JloptError("missing value for $arg"))
        return args[i]
    end
    plugin(name) = startswith(basename(name), "libjulia-codegen") ||
        throw(JloptError("cannot load plugin $name: only Julia's own passes are available"))
    while i <= length(args)
        arg = args[i]
        if (m = match(r"^--?passes=(.*)$", arg)) !== nothing
            opts.pipeline = m[1]
        elseif arg == "-p" || arg == "--passes" || arg == "-passes"
            opts.pipeline = value!(arg)
        elseif arg == "-S"
            opts.text = true
        elseif arg == "-o"
            opts.output = value!(arg)
        elseif (m = match(r"^-o(.+)$", arg)) !== nothing
            opts.output = m[1]
        elseif (m = match(r"^--?mtriple=(.*)$", arg)) !== nothing
            opts.triple = m[1]
        elseif (m = match(r"^--?mcpu=(.*)$", arg)) !== nothing
            opts.cpu = m[1]
        elseif (m = match(r"^--?mattr=(.*)$", arg)) !== nothing
            # (a list, which repeated options extend)
            opts.features = join(filter(!isempty, [something(opts.features, ""), m[1]]), ",")
        elseif occursin(LLVM_OPTIONS, arg)
            push!(opts.llvm_options, "-" * lstrip(arg, '-'))
        elseif (m = match(r"^--?enable-new-pm=([01])$", arg)) !== nothing
            opts.new_pm = m[1] == "1"
        elseif (m = match(r"^--?opaque-pointers=([01])$", arg)) !== nothing
            m[1] == "1" || throw(JloptError("typed pointers are not supported"))
        elseif (m = match(r"^--load-pass-plugin=(.*)$", arg)) !== nothing
            plugin(m[1])
        elseif arg == "--load-pass-plugin" || arg == "-load" || arg == "--load"
            plugin(value!(arg))
        elseif (m = match(r"^--?load=(.*)$", arg)) !== nothing
            plugin(m[1])
        elseif arg == "-h" || arg == "--help"
            throw(JloptError(JLOPT_USAGE))
        elseif arg == "-"
            opts.input === nothing || throw(JloptError("more than one input file"))
            opts.input = arg
        elseif (m = match(r"^-([A-Za-z][A-Za-z0-9]*)$", arg)) !== nothing &&
               haskey(LEGACY_PASSES, m[1])
            push!(opts.legacy, m[1])
        elseif startswith(arg, "-")
            throw(JloptError("unknown option $arg"))
        else
            opts.input === nothing || throw(JloptError("more than one input file"))
            opts.input = arg
        end
        i += 1
    end
    if !isempty(opts.legacy)
        opts.new_pm && throw(JloptError("legacy pass names require -enable-new-pm=0"))
        opts.pipeline === nothing ||
            throw(JloptError("-passes cannot be combined with legacy pass names"))
        opts.pipeline = legacy_pipeline(opts.legacy)
    end
    return opts
end

# Parse the input like `opt` does, which names the module after the input file. A
# `datalayout` is that of a module without one, which the text parser needs to know
# before it parses the module: it gives a load, store or alloca without an alignment that
# of the data layout. (Bitcode has the alignments of all of them.)
function parse_input(data::Vector{UInt8}, name::String;
                     datalayout::Union{Nothing,String}=nothing)
    bitcode = length(data) >= 4 && (data[1:4] == b"BC\xc0\xde" || data[1:4] == b"\xde\xc0\x17\x0b")
    try
        if bitcode
            mod = parse(LLVM.Module, data; name)
            datalayout === nothing || (mod.datalayout = datalayout)
            return mod
        end
        text = String(copy(data))
        if datalayout !== nothing
            # (an empty layout in the input is none, but would override one in front)
            empty = r"^[ \t]*target[ \t]+datalayout[ \t]*=[ \t]*\"\"[ \t]*(;.*)?\r?$"m
            text = "target datalayout = \"$datalayout\"\n" * replace(text, empty => "")
        end
        return parse(LLVM.Module, text; name)
    catch err
        err isa LLVMException || rethrow()
        # the text parser's errors start with the file name already
        throw(JloptError(bitcode ? "$name: $(err.info)" : err.info))
    end
end

"""
    JuliaIR.jlopt(args::Vector{String}; stdin=stdin, stdout=stdout)

Run the `jlopt` driver in this process: parse the module from the input named in `args`
(or read from `stdin`), run the pipeline, and write the result to `stdout` or the file
named by `-o`. Throws a [`JuliaIR.JloptError`](@ref) for usage errors, and the
exception of a failing pass otherwise. See `bin/jlopt --help` for the options.
"""
function jlopt(args::Vector{String}; @nospecialize(stdin::IO=stdin),
               @nospecialize(stdout::IO=stdout))
    # (not specialized on the streams, which may be files, pipes or terminals, so that the
    # code compiled by the precompilation workload serves them all)
    opts = parse_jlopt_args(args)
    opts.pipeline === nothing && throw(JloptError("no pipeline given; use -passes=..."))
    pipeline = port_pipeline(opts.pipeline)

    input = something(opts.input, "-")
    data = if input == "-"
        read(stdin)
    else
        isfile(input) || throw(JloptError("$input: No such file"))
        read(input)
    end
    name = input == "-" ? "<stdin>" : input

    # LLVM's options also apply to the pipelines of Julia's JIT, which compiles the Julia
    # code of the passes when they first run: with `-print-before` etc., those would print
    # the IR of that code too. Running the pipeline once before setting the options
    # compiles what the actual run needs. The options can't be unset, so only a process
    # that hasn't set any yet can warm up without printing.
    if !LLVM_OPTIONS_SET[] && any(startswith(r"--?print-"), opts.llvm_options)
        ledger = LEDGER[]
        # (with a ledger, writing to it needs compiling too)
        isempty(ledger) || (LEDGER[] = Sys.iswindows() ? "NUL" : "/dev/null")
        try
            run_jlopt(opts, pipeline, data, name, stdout; warmup=true)
        catch err
            # the actual run reports the same failure
            err isa InterruptException && rethrow()
        finally
            LEDGER[] = ledger
        end
    end
    ledger_write("jlopt", pipeline)
    if !isempty(opts.llvm_options)
        LLVM.clopts(opts.llvm_options...)
        LLVM_OPTIONS_SET[] = true
    end
    run_jlopt(opts, pipeline, data, name, stdout)
    return
end

# run the pipeline on the input and write the output, except in a warm-up run
function run_jlopt(opts::JloptOptions, pipeline::String, data, name::String,
                   @nospecialize(stdout::IO); warmup::Bool=false)
    # Compile what this calls on every path before running it, as `@time` does. From Julia
    # 1.15 on, a callee on a path that might not run is otherwise compiled when first
    # called, and the warm-up doesn't write the output: the actual run would compile
    # writing it, and print that code's IR.
    Base.Experimental.@force_compile
    @dispose ctx=Context(; opaque_pointers=true) begin
        # (like opt, an empty `-mtriple` keeps the module's triple)
        triple = isempty(something(opts.triple, "")) ? nothing : LLVM.normalize(opts.triple)
        mod = parse_input(data, name)
        try
            triple === nothing || (mod.triple = triple)
            cpu, features = resolve_cpu(opts.cpu, opts.features)
            tm = target_machine(mod; cpu=something(cpu, ""),
                                features=something(features, ""))
            try
                # Like opt (LLVM 18 and later), give a module without a data layout that of
                # the target machine of its triple. opt gives it to the parser, which uses
                # it for instructions without an alignment: parse the input again with it.
                if tm !== nothing && LLVM.version() >= v"18" &&
                   isempty(string(mod.datalayout))
                    reparsed = parse_input(data, name; datalayout=DataLayout(string, tm))
                    dispose(mod)
                    mod = reparsed
                    triple === nothing || (mod.triple = triple)
                end
                # like opt, refuse broken input (given its data layout), and verify the
                # output below
                verify(mod)
                # like opt, also without a target machine (when LLVM lacks the module's
                # target), as long as the triple has an architecture
                LLVM.Triple(mod.triple).arch === :unknown ||
                    set_function_attributes!(mod, something(cpu, ""),
                                             something(features, ""))
                # the target that CPUFeatures folds for, if given (of one type either way)
                cpu_target = @NamedTuple{target_cpu::Union{Nothing,String},
                                         target_features::Union{Nothing,String}}((cpu, features))
                @dispose pb=PassBuilder() begin
                    register!(pb; ports=true,
                              options=Dict{String,NamedTuple}(CPU_FEATURES.name => cpu_target))
                    add!(pb, pipeline)
                    run!(pb, mod, tm)
                end
            finally
                tm === nothing || dispose(tm)
            end
            verify(mod)
            if warmup
                # what writing the output compiles, without writing it
                opts.text ? string(mod) : convert(Vector{UInt8}, mod)
            else
                write_output(mod, opts, stdout)
            end
        finally
            dispose(mod)
        end
    end
    return
end

# The CPU and features of `-mcpu` and `-mattr`, resolved like `opt` does: the CPU `native`
# is the host's, with the host's features before those given.
function resolve_cpu(cpu::Union{Nothing,String}, features::Union{Nothing,String})
    cpu == "native" || return cpu, features
    return LLVM.host_cpu_name(),
           join(filter(!isempty, [LLVM.host_cpu_features(), something(features, "")]), ",")
end

# Like `opt`, optimize for the module's target if it has one (with the CPU and features
# of `-mcpu` and `-mattr`, the default ones otherwise), which determines e.g. the cost
# model of the vectorizer.
function target_machine(mod::LLVM.Module; cpu::String="", features::String="")
    triple = mod.triple
    isempty(triple) && return nothing
    LLVM.InitializeAllTargetInfos()
    LLVM.InitializeAllTargets()
    LLVM.InitializeAllTargetMCs()
    target = try
        LLVM.Target(; triple)
    catch err
        err isa ArgumentError || rethrow()
        println(Base.stderr, "jlopt: WARNING: failed to create target machine for '$triple': ",
                sprint(showerror, err))
        return nothing
    end
    return LLVM.TargetMachine(target, triple; cpu, features)
end

# Like `opt` (`codegen::setFunctionAttributes`), give every function the CPU unless it has
# one, and append the features to its own: the functions' attributes take precedence over
# the target machine's.
function set_function_attributes!(mod::LLVM.Module, cpu::String, features::String)
    for f in LLVM.functions(mod)
        attrs = f.function_attributes
        if !isempty(cpu) && !haskey(attrs, "target-cpu")
            push!(attrs, StringAttribute("target-cpu", cpu))
        end
        if !isempty(features)
            old = haskey(attrs, "target-features") ? attrs["target-features"].value : ""
            delete!(attrs, "target-features")
            push!(attrs, StringAttribute("target-features",
                                         isempty(old) ? features : old * "," * features))
        end
    end
    return mod
end

function write_output(mod::LLVM.Module, opts::JloptOptions, @nospecialize(stdout::IO))
    function emit(@nospecialize(io::IO))
        if opts.text
            print(io, string(mod))
        else
            write(io, mod)
        end
    end
    if opts.output == "-"
        emit(stdout)
    else
        open(emit, opts.output, "w")
    end
end

# the entry point of bin/jlopt: report errors like `opt` does, and abort (so that
# `not --crash` holds) when a pass found the IR to be invalid
function jlopt_main(args::Vector{String})
    try
        jlopt(args)
        return 0
    catch err
        message, fatal = error_report(err, catch_backtrace())
        println(Base.stderr, message)
        if fatal
            flush(Base.stderr)
            ccall(:abort, Cvoid, ())
        end
        return 1
    end
end

# The message that `jlopt_main` reports for an error, and whether it is fatal. Formatted
# into a string rather than onto the standard error stream (whose properties, like color,
# it keeps): printing an error compiles for the stream's type, which differs between
# terminals, pipes and files, while the precompilation workload can compile this for all.
function error_report(@nospecialize(err), bt)
    render(args...) = sprint(showerror, args...; context=Base.stderr)
    err isa JloptError && return render(err), false
    ex = err isa PassException ? err.ex : err
    if ex isa FatalPassError || ex isa GCInvariantError
        return render(ex isa FatalPassError ? ex.ex : ex), true
    end
    if ex isa UnsupportedInputError || ex isa RuntimeError || ex isa CPUFeaturesError ||
       ex isa DeclarationError
        return render(ex), false
    end
    return "jlopt: " * render(err, bt), false
end
