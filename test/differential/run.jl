# Differential test of the ports against Julia's C++ passes, on the running Julia's LLVM.
#
#   julia --project=test/differential test/differential/run.jl [options] INPUT...
#
# For each pass in passes.jl and each module in the inputs (`.ll` files, or directories
# searched for them), run the C++ pass and the port on independent copies of the module,
# behind the same C++ prefix pipeline, and compare the results: the IR after normalizing
# local value names, whether it verifies, the errors, and the remarks. Differences that
# exceptions.toml records for the pass are reported as such; any other difference is a
# finding, and makes the run fail.
#
# Options:
#   --pass NAME        only this pass (Julia's name; repeatable)
#   --out DIR          where results, diffs and the worker log go (default: a temp dir)
#   --exceptions FILE  the recorded differences (default: exceptions.toml next to this file)
#   --timeout SECONDS  how long one pass may run on one module (default 300)
#   --quiet            don't print the diffs of unexplained differences
#   --report           only report the results of an earlier run in --out (e.g. after
#                      changing exceptions.toml)
#
# Julia's C++ passes abort the process on some inputs (a verifier rejecting IR, a crash),
# and can hang, so the passes run in a worker process: when it dies or hangs, the
# supervising process records that for the module it was processing and starts a new
# worker, which continues with the next one.

using JuliaIR, LLVM, LLVM.IR, LLVM.Passes, TOML
using LLVM: API

include("passes.jl")

## arguments

Base.@kwdef mutable struct Options
    passes::Vector{String} = String[]
    out::String = ""
    exceptions::String = joinpath(@__DIR__, "exceptions.toml")
    timeout::Float64 = 300
    quiet::Bool = false
    report::Bool = false
    worker::Bool = false
    inputs::Vector{String} = String[]
end

function parse_args(args)
    opts = Options()
    i = 1
    function value!()
        i += 1
        i <= length(args) || error("missing value for $(args[i-1])")
        args[i]
    end
    while i <= length(args)
        arg = args[i]
        if arg == "--pass"
            push!(opts.passes, value!())
        elseif arg == "--out"
            opts.out = value!()
        elseif arg == "--exceptions"
            opts.exceptions = value!()
        elseif arg == "--timeout"
            opts.timeout = parse(Float64, value!())
        elseif arg == "--quiet"
            opts.quiet = true
        elseif arg == "--report"
            opts.report = true
        elseif arg == "--worker"
            opts.worker = true
        elseif startswith(arg, "--")
            error("unknown option $arg")
        else
            push!(opts.inputs, arg)
        end
        i += 1
    end
    isempty(opts.inputs) && error("no inputs given")
    for name in opts.passes
        any(s -> s.name == name, PASS_SPECS) ||
            error("unknown pass $name; known: $(join([s.name for s in PASS_SPECS], ", "))")
    end
    return opts
end


## jobs

struct Input
    id::String      # name in reports and exceptions: <directory name>/<relative path>
    path::String
end

function collect_inputs(paths)
    inputs = Input[]
    for path in paths
        if isfile(path)
            push!(inputs, Input(basename(path), path))
        elseif isdir(path)
            path = rstrip(path, '/')
            for (root, _, files) in walkdir(path), file in sort(files)
                endswith(file, ".ll") || continue
                full = joinpath(root, file)
                push!(inputs, Input(joinpath(basename(path), relpath(full, path)), full))
            end
        else
            error("input $path does not exist")
        end
    end
    isempty(inputs) && error("no .ll files in $(join(paths, ", "))")
    sort!(inputs; by=i -> i.id)
    for (a, b) in zip(inputs, inputs[2:end])
        a.id == b.id && error("inputs $(a.path) and $(b.path) have the same name $(a.id)")
    end
    return inputs
end

struct Job
    spec::PassSpec
    input::Input
    prefix::String
    prepare::String
    variant::String
    key::String
end

function collect_jobs(opts)
    inputs = collect_inputs(opts.inputs)
    jobs = Job[]
    skipped = String[]
    for spec in PASS_SPECS
        isempty(opts.passes) || spec.name in opts.passes || continue
        cpp = last(first(pipelines(spec, spec.cpp)))
        if !available(cpp)
            push!(skipped, spec.name)
            continue
        end
        for input in inputs, prefix in spec.prefixes
            pipeline = prefix_pipeline(prefix)
            isempty(pipeline) || available(pipeline) || continue
            for (plabel, _) in spec.prepare, (vlabel, _) in pipelines(spec, spec.cpp)
                key = join([spec.name, input.id, prefix, plabel, vlabel], " | ")
                push!(jobs, Job(spec, input, prefix, plabel, vlabel, key))
            end
        end
    end
    names = Dict{String,String}()
    for job in jobs
        other = get!(names, output_name(job), job.key)
        other == job.key || error("jobs $other and $(job.key) would share their output files")
    end
    return jobs, skipped
end

# the base name of the files with a job's outputs and their diff
output_name(job::Job) =
    replace(join([job.spec.name, job.input.id, job.prefix, job.prepare, job.variant], "."),
            r"[^A-Za-z0-9_.+-]" => "_", r"\.+" => ".")


## running the passes (worker)

# the module's text with the local names (arguments, blocks, instructions) removed, so
# that LLVM numbers them: differences in naming are not differences in behaviour
function normalized(mod::LLVM.Module)
    for f in LLVM.functions(mod)
        LLVM.isdeclaration(f) && continue
        for arg in LLVM.parameters(f)
            LLVM.name!(arg, "")
        end
        for bb in LLVM.blocks(f)
            LLVM.name!(bb, "")
            for inst in LLVM.instructions(bb)
                LLVM.name!(inst, "")
            end
        end
    end
    return inline_attribute_groups(string(mod))
end

# Attribute groups are numbered in the order LLVM meets them, so a declaration that one
# side adds renumbers the others: refer to each group by its contents instead (which
# makes the `; Function Attrs:` comments redundant).
function inline_attribute_groups(text::String)
    groups = Dict(m[1] => m[2] for m in eachmatch(r"^attributes #(\d+) = \{ (.*) \}$"m, text))
    lines = filter(l -> !startswith(l, "attributes #") && !startswith(l, "; Function Attrs:"),
                   split(text, '\n'))
    return replace(join(lines, '\n'), r"(?<= )#(\d+)(?=[ ,]|$)"m => function (ref)
        group = get(groups, ref[2:end], nothing)
        group === nothing ? ref : "#{ $group }"
    end)
end

# a message on one line, for comparisons and exceptions
one_line(msg, n=2000) = first(join(split(strip(msg), r"\s*\n\s*"), " | "), n)

function error_text(spec::PassSpec, err)
    if err isa LLVM.PassException
        # the backtrace goes to the worker log, the error into the comparison
        showerror(stderr, err)
        println(stderr)
        err = err.ex
    end
    msg = sprint(showerror, err)
    if spec.aborts && err isa JuliaIR.GCInvariantError
        # the C++ prints the same messages, without the header naming the function
        return "! rejected | " * one_line(split(msg, '\n'; limit=2)[end])
    end
    return "! error: " * one_line(msg)
end

# The ports apply improvements of later Julia versions to the IR of every version. Each has
# an option that leaves it out, which the ports are compared with on the versions whose C++
# doesn't have it, in the pass and in the pipelines that run it.
const PORT_OPTIONS = let v = JuliaIR.Dialect(VERSION).minor
    Dict{String,NamedTuple}(
        "jl-late-lower-gc-frame" => (;
            slot_resets = v >= v"1.12",     # JuliaLang/julia#52935
            frame_elision = v >= v"1.13",   # JuliaLang/julia#58794
            root_allocas_first = v <= v"1.11",  # JuliaLang/julia#55767
            prologue_store_elision = v >= v"1.12",  # JuliaLang/julia#55767
            fresh_barrier_elision = v >= v"1.14",   # JuliaLang/julia#63878
            extract_simplify = v >= v"1.12",        # JuliaLang/julia#55045
        ),
        "jl-final-lower-gc" => (;
            skip_unused = v >= v"1.13",     # JuliaLang/julia#57380
            debugloc_next = v == v"1.10",   # JuliaLang/julia#50741
            frame_slot_bytes = v >= v"1.15",    # JuliaLang/julia#65275
        ))
end

# run a pipeline on a copy of `text` (in its own context, so that type names don't clash)
function run_side(spec::PassSpec, text::String, pipeline::String)
    remarks = LLVM.Remark[]
    out = @dispose ctx=Context(; opaque_pointers=true) begin
        mod = parse(LLVM.Module, text)
        tm = JuliaIR.target_machine(mod)
        try
            @dispose pb=PassBuilder(; remarks=r -> push!(remarks, r)) begin
                JuliaIR.register!(pb; ports=true, options=PORT_OPTIONS)
                add!(pb, pipeline)
                tm === nothing ? run!(pb, mod) : run!(pb, mod, tm)
            end
            invalid = try
                verify(mod)
                ""
            catch err
                "\n! invalid IR: " * one_line(sprint(showerror, err), 500)
            end
            normalized(mod) * invalid
        catch err
            error_text(spec, err)
        finally
            tm === nothing || dispose(tm)
            dispose(mod)
        end
    end
    for r in remarks
        r.pass_name in spec.remarks || continue
        out *= "\n! remark $(r.kind) $(r.pass_name) $(r.name) in $(r.function_name): $(r.message)"
    end
    return out
end

# the module after the prefix and the preparation, or a status (and why) if there is
# nothing to compare
function prepared_input(job::Job)
    text = read(job.input.path, String)
    @dispose ctx=Context(; opaque_pointers=true) begin
        mod = try
            parse(LLVM.Module, text)
        catch
            return :unparsable => ""
        end
        try
            try
                verify(mod)
            catch
                return :invalid_input => ""
            end
            prefix = prefix_pipeline(job.prefix)
            if !isempty(prefix)
                try
                    tm = JuliaIR.target_machine(mod)
                    @dispose pb=PassBuilder() begin
                        add!(pb, prefix)
                        tm === nothing ? run!(pb, mod) : run!(pb, mod, tm)
                    end
                    tm === nothing || dispose(tm)
                    verify(mod)
                catch err
                    return :prefix_failed => one_line(sprint(showerror, err), 300)
                end
            end
            prepare = Dict(job.spec.prepare)[job.prepare]
            prepare(mod)
            return string(mod)
        finally
            dispose(mod)
        end
    end
end

struct Paths
    out::String
    results::String
    inflight::String
    inflight_port::String
    diffs::String
    log::String
end
Paths(out) = Paths(out, joinpath(out, "results.tsv"), joinpath(out, "inflight"),
                   joinpath(out, "inflight.port"), joinpath(out, "diffs"),
                   joinpath(out, "worker.log"))

const MARKER = "##JULIAIR-DIFFERENTIAL"

function mark!(paths::Paths, job::Job, side::String)
    write(paths.inflight, job.key * "\t" * side)
    println(stderr, "\n", MARKER, " ", job.key, " ", side)
    flush(stderr)
end

function unified_diff(a::String, b::String)
    dir = mktempdir()
    fa = joinpath(dir, "cpp"); fb = joinpath(dir, "port")
    write(fa, a * "\n"); write(fb, b * "\n")
    d = read(ignorestatus(`diff -U2 --label C++ --label port $fa $fb`), String)
    rm(dir; recursive=true)
    return d
end

status_only(out) =
    join(["! ok"; filter(l -> startswith(l, "! invalid IR"), split(out, '\n'))], '\n')

function record!(paths::Paths, job::Job, status::Symbol; changed::Bool=false,
                 cpp::String="", port::String="", note::String="")
    file = ""
    if status === :compared
        # when only one side failed, the other's module is not what differs, but whether
        # it verifies still is
        startswith(cpp, "! ") && !startswith(port, "! ") && (port = status_only(port))
        startswith(port, "! ") && !startswith(cpp, "! ") && (cpp = status_only(cpp))
        if cpp == port
            status = :identical
        else
            status = :different
            file = output_name(job)
            mkpath(paths.diffs)
            write(joinpath(paths.diffs, file * ".cpp.txt"), cpp)
            write(joinpath(paths.diffs, file * ".port.txt"), port)
            write(joinpath(paths.diffs, file * ".diff"), unified_diff(cpp, port))
        end
    end
    open(paths.results, "a") do io
        println(io, join([job.key, status, changed ? "changed" : "", file,
                          replace(note, '\t' => ' ')], '\t'))
    end
end

# process every job without a result, in order
function worker(opts::Options)
    paths = Paths(opts.out)
    # the C++ passes only report remarks that are enabled
    names = unique(vcat([s.remarks for s in PASS_SPECS]...))
    isempty(names) || LLVM.clopts(["-pass-remarks$k=" * join(names, '|')
                                   for k in ("", "-missed", "-analysis")]...)
    jobs, _ = collect_jobs(opts)
    done = Set(first(split(l, '\t')) for l in eachline(paths.results))
    cache = Dict{Tuple{String,String,Any},Any}()
    for job in jobs
        job.key in done && continue
        mark!(paths, job, "prefix")
        prepare = Dict(job.spec.prepare)[job.prepare]
        before = get!(cache, (job.input.id, job.prefix, prepare)) do
            prepared_input(job)
        end
        if before isa Pair
            record!(paths, job, first(before); note=last(before))
            continue
        end
        if !occursin(job.spec.inputs, before)
            record!(paths, job, :no_input)
            continue
        end
        port_pipe = Dict(pipelines(job.spec, job.spec.port))[job.variant]
        cpp_pipe = Dict(pipelines(job.spec, job.spec.cpp))[job.variant]
        mark!(paths, job, "port")
        port = run_side(job.spec, before, port_pipe)
        write(paths.inflight_port, port)
        local cpp
        for _ in 1:job.spec.cpp_runs
            mark!(paths, job, "cpp")
            cpp = run_side(job.spec, before, cpp_pipe)
            cpp == port && break
        end
        unchanged = @dispose ctx=Context(; opaque_pointers=true) begin
            normalized(parse(LLVM.Module, before))
        end
        record!(paths, job, :compared; changed=(cpp != unchanged), cpp, port)
    end
    rm(paths.inflight; force=true)
    rm(paths.inflight_port; force=true)
    return
end


## supervision

# what the worker printed for a job's side before it died, and the signal that killed it
# (from Julia's report, `[pid] signal 6 (-6): Aborted` or `[pid] signal (6.-6): Aborted`)
function crash_output(paths::Paths, key::String, side::String)
    log = read(paths.log, String)
    marker = "$MARKER $key $side\n"
    i = findlast(marker, log)
    text = i === nothing ? "" : log[last(i)+1:end]
    lines = String[]
    signal = nothing
    for line in split(text, '\n')
        m = match(r"^\[\d+\] signal \(?(\d+)", line)
        if m !== nothing
            signal = parse(Int, m[1])
            push!(lines, "signal $signal")
            break
        end
        push!(lines, line)
    end
    return one_line(join(lines, '\n')), signal
end

function supervise(opts::Options, jobs)
    paths = Paths(opts.out)
    project = dirname(Base.active_project())
    args = ["--worker", "--out", opts.out, "--timeout", string(opts.timeout)]
    for p in opts.passes
        push!(args, "--pass", p)
    end
    append!(args, opts.inputs)
    cmd = `$(Base.julia_cmd()) --project=$project $(@__FILE__) $args`
    # the C++ passes abort on some inputs, and each abort would dump a core of the worker
    Sys.isunix() && (cmd = `sh -c 'ulimit -c 0 && exec "$@"' sh $cmd`)
    byname = Dict(job.key => job for job in jobs)
    while true
        rm(paths.inflight; force=true)
        hung = false
        proc = open(paths.log, "a") do log
            p = run(pipeline(cmd; stdout=log, stderr=log); wait=false)
            while !process_exited(p)
                sleep(0.2)
                if isfile(paths.inflight) && time() - mtime(paths.inflight) > opts.timeout
                    hung = true
                    kill(p, 9)
                    wait(p)
                end
            end
            p
        end
        success(proc) && !hung && break
        isfile(paths.inflight) ||
            error("the worker failed outside of a job; see $(paths.log)")
        key, side = split(read(paths.inflight, String), '\t')
        job = byname[key]
        what, signal = hung ? ("timed out after $(opts.timeout) s", nothing) :
                              crash_output(paths, String(key), String(side))
        # errors of the passes are caught, so an uncaught one is the harness's own
        occursin("ERROR: LoadError", what) &&
            error("the worker failed on $key ($side):\n$what")
        if side == "prefix"
            record!(paths, job, :prefix_failed; note=what)
        elseif side == "port"
            record!(paths, job, :compared; changed=true, cpp="! not run",
                    port="! crashed | " * what)
        else
            port = isfile(paths.inflight_port) ? read(paths.inflight_port, String) : ""
            # a verifier rejects input with abort(); any other end is a crash
            if job.spec.aborts && signal == 6
                cpp = "! rejected | " * chopsuffix(what, " | signal 6")
            else
                cpp = "! crashed | " * what
            end
            record!(paths, job, :compared; changed=true, cpp, port)
        end
    end
end


## exceptions and the report

struct Recorded
    pass::String
    glob::String
    input::Regex
    julia::Vector{String}
    prefix::String
    side::String
    lines::Regex
    action::Symbol      # :delete, :replace, :accept or :canonicalize
    replacement::String # for :replace; the canonicalization's name for :canonicalize
    reason::String
    decision::String
end

glob_regex(glob) = Regex("^" * join(["\\Q$(part)\\E" for part in split(glob, '*')], ".*") * "\$")

function load_exceptions(file)
    isfile(file) || return Recorded[]
    exceptions = Recorded[]
    # (in a fixed order: the rewrites of different passes can apply to the same line)
    for (pass, entries) in sort(collect(TOML.parsefile(file)); by=first), e in entries
        where = "an entry of $pass in $file"
        for k in keys(e)
            k in ("input", "julia", "prefix", "side", "lines", "replace", "accept",
                  "canonicalize", "reason", "decision") || error("unknown key $k in $where")
        end
        all(k -> haskey(e, k), ("side", "reason", "decision")) ||
            error("$where lacks side, reason or decision")
        e["side"] in ("cpp", "port", "both") || error("$where: side must be cpp, port or both")
        haskey(e, "lines") + haskey(e, "accept") + haskey(e, "canonicalize") == 1 ||
            error("$where needs one of lines, accept or canonicalize")
        if haskey(e, "accept")
            e["side"] == "both" && error("$where: accept needs side cpp or port")
            action, pattern, replacement = :accept, e["accept"], ""
        elseif haskey(e, "canonicalize")
            haskey(CANONICALIZATIONS, e["canonicalize"]) ||
                error("$where: unknown canonicalization $(e["canonicalize"])")
            action, pattern, replacement = :canonicalize, "", e["canonicalize"]
        else
            action = haskey(e, "replace") ? :replace : :delete
            pattern, replacement = e["lines"], get(e, "replace", "")
        end
        glob = get(e, "input", "*")
        push!(exceptions, Recorded(pass, glob, glob_regex(glob), get(e, "julia", String[]),
                                   get(e, "prefix", ""), e["side"], Regex(pattern), action,
                                   replacement, e["reason"], e["decision"]))
    end
    return exceptions
end

minor() = "$(VERSION.major).$(VERSION.minor)"

# exceptions are recorded per dialect: a Julia newer than the known versions has the
# newest one's
function dialect_minor()
    minor = JuliaIR.Dialect(VERSION).minor
    return "$(minor.major).$(minor.minor)"
end

applies(e::Recorded, job::Job) = (e.pass == job.spec.name || e.pass in job.spec.inherits) &&
    occursin(e.input, job.input.id) && (isempty(e.julia) || dialect_minor() in e.julia) &&
    (isempty(e.prefix) || e.prefix == job.prefix)

# The lines of an output that are compared (blank lines carry nothing), after the rewrites
# of `exceptions` for that side: first those of lines, then the canonicalizations, which
# see the lines as rewritten. Returns them and the indices of the exceptions that changed
# a line.
function rewritten(text, side, exceptions)
    lines = filter(l -> !isempty(strip(l)), split(text, '\n'))
    used = Int[]
    order = sort(eachindex(exceptions); by=i -> exceptions[i].action === :canonicalize)
    for i in order
        e = exceptions[i]
        e.action === :accept && continue
        e.side == side || e.side == "both" || continue
        if e.action === :canonicalize
            out = CANONICALIZATIONS[e.replacement](lines)
            out == lines || push!(used, i)
            lines = out
            continue
        end
        out = String[]
        for line in lines
            if occursin(e.lines, line)
                push!(used, i)
                e.action === :delete && continue
                line = replace(line, e.lines => SubstitutionString(e.replacement))
            end
            push!(out, line)
        end
        lines = out
    end
    return lines, used
end

# Rewrites of an output that hide a deviation that a regex can't describe. Each takes
# and returns the lines of an output.
const CANONICALIZATIONS = Dict{String,Function}()

# The frame slots of a GC frame are interchangeable when every use agrees on which is
# which and each gets as much room: name each slot value by its first use and replace its
# index by its extent, the distance to the next slot or the end of the frame, listed after
# the function's header. A port whose slots have the C++'s extents has disjoint ranges in
# the frame that are as large as the C++'s, whatever their order. Only slots whose index is
# fetched once are renamed (allocas, sret roots, tracked stores); the slot of a colored root
# is fetched at each of its stores and keeps its index, bounding the extents of the others.
# Over-aligned frames are left unchanged: padding makes extents depend on allocation
# order, but comparing only the set of indices would hide overlapping or undersized
# slots. An index outside its frame also prevents canonicalization.
function canonical_frame_slots(lines)
    out = String.(lines)
    starts = findall(l -> startswith(l, "define "), out)
    for (k, from) in enumerate(starts)
        body = from:(k < length(starts) ? starts[k+1] - 1 : length(out))
        sizes = Dict{String,Int}()
        aligned = Set{String}()
        fetched = Dict{String,Tuple{String,Int}}()  # slot value => (frame, index)
        valid = true
        for i in body
            m = match(r"^  (%\d+) = call (align \d+ )?ptr @julia\.new_gc_frame\(i32 (\d+)\)$",
                      out[i])
            if m !== nothing
                sizes[m[1]] = parse(Int, m[3])
                m[2] === nothing || push!(aligned, m[1])
            end
            m = match(r"^  (%\d+) = call ptr @julia\.get_gc_frame_slot\(ptr (%\d+), i32 (\d+)\)$",
                      out[i])
            m === nothing && continue
            slot = (String(m[2]), parse(Int, m[3]))
            valid &= slot[2] < get(sizes, slot[1], 0)
            fetched[m[1]] = slot
        end
        uses = Dict{Tuple{String,Int},Int}()
        foreach(s -> uses[s] = get(uses, s, 0) + 1, values(fetched))
        slots = filter(((_, s),) -> uses[s] == 1, fetched)
        (valid && isempty(aligned) && !isempty(slots)) || continue
        function extent((frame, index))
            next = [i for (f, i) in values(fetched) if f == frame && i > index]
            return (isempty(next) ? sizes[frame] : minimum(next)) - index
        end
        names = Dict{String,String}()
        name(v) = get!(() -> "%slot$(length(names) + 1)", names, v)
        for i in body
            m = match(r"^  (%\d+) = call ptr @julia\.get_gc_frame_slot\(", out[i])
            if m !== nothing && haskey(slots, m[1])
                out[i] = "  %slot = call ptr @julia.get_gc_frame_slot(ptr $(slots[m[1]][1]), i32 ?)"
            else
                out[i] = replace(out[i], r"%\d+\b" => v -> haskey(slots, v) ? name(v) : v)
            end
        end
        unused = sort([v for v in keys(slots) if !haskey(names, v)]; by=v -> slots[v])
        foreach(name, unused)
        function entry(v)
            frame, _ = slots[v]
            "$(names[v]) = $frame + $(extent(slots[v]))"
        end
        listing = sort(map(entry, collect(keys(slots))))
        out[from] *= "\n; frame slots: " * join(listing, ", ")
    end
    return out
end
CANONICALIZATIONS["frame slots"] = canonical_frame_slots

# Julia 1.14 (JuliaLang/julia#64681, backported to 1.13.5 and 1.10.14) computes the frame
# slot address of a rooted alloca again in each block that uses it, and that of a tracked
# store right before the store; older versions compute both once, right after the frame is
# created. It also resets the slots of values that died at a safepoint in the order of the
# slots, at the safepoint's debug location. Bring both placements to one form: a slot
# whose every fetch has a single use, a store to it (tracked stores, and the stores and
# resets of colored roots, which both placements fetch at each store), is fetched right
# before that store; any other slot is fetched once, right after the frame is created, in
# the order of the slots; adjacent resets are in the order of their slots, without a debug
# location. The values and blocks of the function are then numbered in the order of their
# definitions. This applies to the frame as LateLowerGCFrame leaves it
# (`julia.new_gc_frame`, `julia.get_gc_frame_slot`) and as FinalLowerGC lowers it (an
# alloca of pointers, GEPs into it). Each rewrite keeps the function's meaning (it moves
# pure address computations, and reorders null stores to distinct slots), so it can only
# hide where an address is computed, and the order and debug locations of a run of
# resets, also in an alloca
# of pointers that isn't a frame. A module with unnamed types (`%0 = type ...`) or quoted
# names that look like local values (`@"%3"`) is left as is, as the renumbering would
# rename those too. Must run before "frame slots", which tells the slots of allocas by
# their single fetch.
function canonical_slot_addresses(lines)
    out = String.(lines)
    any(l -> occursin(r"^%\d+ = type |\"%\d", l), out) && return out
    frame_res = (r"^  (%\d+) = call (?:align \d+ )?ptr @julia\.new_gc_frame\(i32 \d+\)$",
                 r"^  (%\d+) = alloca (?:ptr, i32 \d+|\[\d+ x ptr\]), align \d+$")
    fetch_res = (r"^  (%\d+) = (call ptr @julia\.get_gc_frame_slot\(ptr (%\d+), i32 (\d+)\)(?:, !dbg !\d+)?)$",
                 r"^  (%\d+) = (getelementptr inbounds ptr, ptr (%\d+), i(?:32|64) (\d+)(?:, !dbg !\d+)?)$")
    match_any(res, line) = something((match(re, line) for re in res)..., Some(nothing))
    starts = findall(l -> startswith(l, "define "), out)
    for from in reverse(starts)
        finish = findnext(==("}"), out, from)
        finish === nothing && continue
        body = out[from+1:finish-1]
        frames = Set{String}()
        fetches = Dict{String,Tuple{String,Int}}()  # address => (frame, slot)
        fetched = Dict{String,String}()             # address => what computes it
        for line in body
            m = match_any(frame_res, line)
            m === nothing || push!(frames, m[1])
        end
        for line in body
            m = match_any(fetch_res, line)
            (m === nothing || !(m[3] in frames)) && continue
            fetches[m[1]] = (String(m[3]), parse(Int, m[4]))
            fetched[m[1]] = m[2]
        end
        isempty(fetches) && continue
        is_slot_fetch(line) = (m = match_any(fetch_res, line)) !== nothing && haskey(fetches, m[1])
        fetch_line(v) = "  $v = $(fetched[v])"
        uses = Dict(v => Int[] for v in keys(fetches))
        for (i, line) in enumerate(body)
            is_slot_fetch(line) && continue
            for m in eachmatch(r"%\d+\b", line)
                haskey(uses, m.match) && push!(uses[m.match], i)
            end
        end
        stored(v) = length(uses[v]) == 1 &&
            occursin(Regex("^  store .*, ptr \\Q$v\\E(?:,|\$)"), body[only(uses[v])])
        sunk = Set(s for s in values(fetches)
                   if all(stored(v) for (v, t) in fetches if t == s))
        hoisted = Dict{Tuple{String,Int},String}()   # slot => the address that stays
        for line in body
            is_slot_fetch(line) || continue
            v = match_any(fetch_res, line)[1]
            fetches[v] in sunk || get!(hoisted, fetches[v], v)
        end
        before = Dict{Int,Vector{String}}()           # line => addresses fetched before it
        for (v, s) in fetches
            s in sunk && push!(get!(before, only(uses[v]), String[]), v)
        end
        moved = String[]
        for (i, line) in enumerate(body)
            is_slot_fetch(line) && continue
            for v in sort(get(before, i, String[]); by=v -> fetches[v])
                push!(moved, fetch_line(v))
            end
            push!(moved, replace(line, r"%\d+\b" => v ->
                haskey(fetches, v) && !(fetches[v] in sunk) ? hoisted[fetches[v]] : v))
            f = match_any(frame_res, line)
            f === nothing && continue
            for s in sort([s for s in keys(hoisted) if s[1] == f[1]]; by=last)
                push!(moved, fetch_line(hoisted[s]))
            end
        end
        # runs of resets (a fetch and a null store to it), without a debug location, in the
        # order of their slots
        reset_at(i) = i < length(moved) && (m = match_any(fetch_res, moved[i])) !== nothing &&
            haskey(fetches, m[1]) && occursin(Regex(
                "^  store ptr(?: addrspace\\(10\\))? null, ptr \\Q$(m[1])\\E, align \\d+(?:, !dbg !\\d+)?\$"), moved[i+1])
        i = 1
        while i <= length(moved)
            j = i
            while reset_at(j)
                j += 2
            end
            if j > i
                pairs = [replace.(moved[k:k+1], r", !dbg !\d+$" => "") for k in i:2:j-1]
                sort!(pairs; by=p -> fetches[match_any(fetch_res, p[1])[1]])
                moved[i:j-1] = reduce(vcat, pairs)
            end
            i = max(j, i + 1)
        end
        # number definitions in order, after the arguments and the entry block; a block's
        # label is padded to a column that depends on its number
        defined = String[]
        for line in moved
            m = match(r"^(?:  (%\d+) = |(\d+):)", line)
            m === nothing || push!(defined, something(m[1], "%" * something(m[2], "")))
        end
        first_number = minimum(v -> parse(Int, v[2:end]), defined)
        number = Dict(v => "%$(first_number + k - 1)" for (k, v) in enumerate(defined))
        renumbered = map(moved) do line
            label = match(r"^(\d+):\s*(.*)$", line)
            label === nothing || (line = "%$(label[1]): $(label[2])")
            line = replace(line, r"%\d+\b" => v -> get(number, v, v))
            label === nothing ? line : String(rstrip(line[2:end]))
        end
        out = [out[1:from]; renumbered; out[finish:end]]
    end
    return out
end
CANONICALIZATIONS["frame slot addresses"] = canonical_slot_addresses

# late-lower-gc.ll's overaligned_gc_padding has two four-pointer allocas, aligned to
# 64 bytes. Slots 6 and 14 in its 18-slot frame are disjoint and large enough for both
# (the two header words make their byte offsets 64 and 128). Match the complete known
# body before allowing their permutation; arbitrary aligned frames remain unchanged.
function canonical_padding_fixture(lines)
    header = "define void @overaligned_gc_padding(<4 x ptr addrspace(10)> %0) {"
    start = findfirst(==(header), lines)
    start === nothing && return lines
    function body(index, first, nonnull)
        second = 7 - first
        attr = nonnull ? "nonnull " : ""
        split("""
            $header
              %2 = call align 64 ptr @julia.new_gc_frame(i32 18)
              %3 = call ptr @julia.get_gc_frame_slot(ptr %2, i32 $index)
              %4 = call ptr @julia.get_gc_frame_slot(ptr %2, i32 $(20-index))
              %5 = call ptr @julia.get_pgcstack()
              call void @julia.push_gc_frame(ptr %2, i32 18)
              store <4 x ptr addrspace(10)> %0, ptr %$first, align 64
              store <4 x ptr addrspace(10)> %0, ptr %$second, align 64
              call void @aligned_short_root_array(ptr $(attr)align 64 %$first)
              call void @aligned_short_root_array(ptr $(attr)align 64 %$second)
              call void @julia.pop_gc_frame(ptr %2)
              ret void
            }""", '\n')
    end
    for nonnull in (false, true), index in (6, 14), first in (3, 4)
        candidate = body(index, first, nonnull)
        span = start:start+length(candidate)-1
        last(span) <= length(lines) || continue
        lines[span] == candidate || continue
        out = String.(lines)
        out[span] = body(14, 3, nonnull)
        return out
    end
    return lines
end
CANONICALIZATIONS["overaligned padding fixture"] = canonical_padding_fixture

# Once FinalLowerGC lowered the frame of that function, its slots are byte offsets that
# later passes optimize, and the order can't be canonicalized: leave the function out of
# the comparison of Julia's pipeline (LateLowerGCFrame's comparison still checks it).
function without_padding_fixture(lines)
    start = findfirst(l -> startswith(l, "define void @overaligned_gc_padding("), lines)
    start === nothing && return lines
    finish = findnext(==("}"), lines, start)
    finish === nothing && return lines
    return [lines[1:start-1]; lines[finish+1:end]]
end
CANONICALIZATIONS["without overaligned padding fixture"] = without_padding_fixture

# FinalLowerGC builds the previous-frame load and address as two C++ call arguments.
# Compilers can emit them in either order. Normalize only an adjacent independent pair
# used solely by the following store; leave every operand, flag and metadata unchanged.
function canonical_frame_push(lines)
    out = String.(lines)
    starts = findall(l -> startswith(l, "define "), out)
    for from in starts
        finish = findnext(==("}"), out, from)
        finish === nothing && continue
        body = join(@view(out[from:finish]), "\n")
        occurrences = Dict{String,Int}()
        for m in eachmatch(r"%\d+\b", body)
            occurrences[m.match] = get(occurrences, m.match, 0) + 1
        end
        for i in from+1:finish-3
            first = match(r"^  (%\d+) = (.*)$", out[i])
            second = match(r"^  (%\d+) = (.*)$", out[i+1])
            (first === nothing || second === nothing) && continue
            load, gep = startswith(first[2], "load ") ? (first, second) : (second, first)
            startswith(load[2], "load ") && startswith(gep[2], "getelementptr ") || continue
            all(m -> get(occurrences, m[1], 0) == 2, (load, gep)) || continue
            # A dependent pair cannot be reordered, even if its users happen to fit.
            ids = Set((load[1], gep[1]))
            any(m -> m.match in ids, eachmatch(r"%\d+\b", load[2] * " " * gep[2])) && continue
            store = match(r"^  store(?: atomic)?(?: volatile)? ptr(?: addrspace\(\d+\))? (%\d+), ptr(?: addrspace\(\d+\))? (%\d+)(?:,| ).*$", out[i+2])
            store === nothing && continue
            (store[1], store[2]) == (load[1], gep[1]) || continue
            a, b = sort([load[1], gep[1]]; by=x -> parse(Int, x[2:end]))
            out[i] = "  $a = $(load[2])"
            out[i+1] = "  $b = $(gep[2])"
            out[i+2] = replace(out[i+2], r"%\d+\b" => v ->
                              v == load[1] ? a : v == gep[1] ? b : v)
        end
    end
    return out
end
CANONICALIZATIONS["GC frame push order"] = canonical_frame_push

# late-lower-gc.ll has two 64-byte-aligned frames with 16 and 20 pointers. Optimizers
# strengthen their non-volatile memsets to align 64 but leave the C++ volatile ones at
# align 16. Check the exact allocation, pointer and byte count before normalizing.
function canonical_frame_zero_alignment(lines)
    out = String.(lines)
    for i in 2:length(out)
        alloca = match(r"^  (%\d+) = alloca \[(16|20) x ptr\], align 64$", out[i-1])
        alloca === nothing && continue
        memset = match(r"^(  call void @llvm\.memset\.p0\.i64\(ptr align )(\d+)( (%\d+), i8 0, i64 (\d+), i1 (?:true|false)\).*)$", out[i])
        memset === nothing && continue
        memset[4] == alloca[1] || continue
        parse(Int, memset[5]) == 8 * parse(Int, alloca[2]) || continue
        parse(Int, memset[2]) in (16, 64) || continue
        out[i] = memset[1] * "16" * memset[3]
    end
    return out
end
CANONICALIZATIONS["GC frame zero alignment"] = canonical_frame_zero_alignment

# Metadata nodes are numbered in the order LLVM meets them, so a node that one side adds
# or drops renumbers the others: number them by their first reference instead (in the IR,
# then in the nodes in that order), and list them in that order. References are only
# looked for outside quoted strings (which escape their quotes as `\22`).
function canonical_metadata_numbers(lines)
    outside_strings(f, text) = join([isodd(i) ? f(part) : part
                                     for (i, part) in enumerate(split(text, '"'))], '"')
    nodes = Dict{String,String}()
    listed = String[]
    body = String[]
    for line in lines
        m = match(r"^!(\d+) = (.*)$", line)
        if m === nothing
            push!(body, line)
        else
            nodes[m[1]] = m[2]
            push!(listed, m[1])
        end
    end
    order = String[]
    number = Dict{String,Int}()
    visit(text) = outside_strings(text) do part
        for m in eachmatch(r"!(\d+)\b", part)
            haskey(number, m[1]) && continue
            push!(order, m[1])
            number[m[1]] = length(order) - 1
        end
        part
    end
    foreach(visit, body)
    k = 1
    while k <= length(order)
        visit(get(nodes, order[k], ""))
        k += 1
    end
    foreach(id -> visit("!$id"), listed)    # nodes that nothing refers to
    renumber(text) = outside_strings(text) do part
        replace(part, r"!(\d+)\b" => ref -> "!$(number[ref[2:end]])")
    end
    defined = sort([id for id in listed]; by=id -> number[id])
    return [renumber.(body); ["!$(number[id]) = $(renumber(nodes[id]))" for id in defined]]
end
CANONICALIZATIONS["metadata numbers"] = canonical_metadata_numbers

# Julia 1.12 (JuliaLang/julia#55682) adds the TLS offset to the thread pointer with an
# `inbounds` GEP, which the port emits on every version: drop the flag from the GEPs whose
# base is the thread pointer that LowerPTLS reads with inline assembly in the same
# function, and from no other GEP.
function without_thread_pointer_inbounds(lines)
    out = String.(lines)
    pointers = Set{String}()
    for (i, line) in enumerate(out)
        startswith(line, "define ") && empty!(pointers)
        m = match(r"^  (%\d+) = call ptr asm \"(?:movq %fs:0, \$0|movl %gs:0, \$0|mrs \$0, tpidr_el0|mrc p15, 0, \$0, c13, c0, 3|mv \$0, tp|mrs \$0, tpidrro_el0\\0A\\09and \$0, \$0, #-8)\", \"=r\"\(\)", line)
        m === nothing || push!(pointers, m[1])
        m = match(r"^(  %\d+ = getelementptr )inbounds (i8, ptr (%\d+), .*)$", line)
        (m !== nothing && m[3] in pointers) || continue
        out[i] = m[1] * m[2]
    end
    return out
end
CANONICALIZATIONS["thread pointer inbounds"] = without_thread_pointer_inbounds

# Whether the recorded deviations explain the difference of two outputs (`:excepted`),
# accept it without a comparison (`:accepted`) or not (`:different`), which exceptions
# took, and the diff that remains.
#
# An exception either rewrites the lines it matches in one side's output (deletes them, or
# replaces the matched text), after which both outputs must be identical, so that it only
# ever allows the deviation it describes; or, for a deviation that changes too much to be
# rewritten away (invalid IR from the C++, a different analysis), accepts the difference
# when a line of that side matches, as long as the other side's output is a module that
# verifies (no error, crash or invalid IR): the outputs are then not compared at all. A
# few deviations that a regex can't describe have a canonicalization of both outputs
# instead (`CANONICALIZATIONS`).
function explain(cpp, port, exceptions)
    sides = Dict("cpp" => cpp, "port" => port)
    for (i, e) in enumerate(exceptions)
        e.action === :accept || continue
        this, other = sides[e.side], sides[e.side == "cpp" ? "port" : "cpp"]
        # (`! ok` stands for a module that verified, when this side failed)
        verifies(text) = (!startswith(text, "! ") || text == "! ok") &&
            !occursin("\n! invalid IR", text)
        matched = filter(l -> occursin(e.lines, l), split(this, '\n'))
        # the accepted side must verify too, unless its failure is what is accepted
        failure(line) = startswith(line, "! ") && !startswith(line, "! remark ")
        if !isempty(matched) && verifies(other) &&
           (any(failure, matched) || verifies(this))
            return :accepted, [i], ""
        end
    end
    cpp_lines, cpp_used = rewritten(cpp, "cpp", exceptions)
    port_lines, port_used = rewritten(port, "port", exceptions)
    cpp_lines == port_lines && return :excepted, union(cpp_used, port_used), ""
    return :different, Int[], unified_diff(join(cpp_lines, '\n'), join(port_lines, '\n'))
end

function report(opts::Options, jobs, skipped)
    paths = Paths(opts.out)
    exceptions = load_exceptions(opts.exceptions)
    used = falses(length(exceptions))
    results = Dict{String,Vector{SubString{String}}}()
    for line in eachline(paths.results)
        fields = split(line, '\t')
        results[fields[1]] = fields
    end
    counts = Dict(spec.name => Dict{Symbol,Int}() for spec in PASS_SPECS
                  if (isempty(opts.passes) || spec.name in opts.passes) &&
                     !(spec.name in skipped))
    findings = Tuple{Job,String,String}[]
    prefix_failures = Dict{Tuple{String,String},String}()
    for job in jobs
        fields = results[job.key]
        status = Symbol(fields[2])
        c = counts[job.spec.name]
        status === :prefix_failed &&
            (prefix_failures[(job.input.id, job.prefix)] = get(fields, 5, ""))
        if status === :different
            base = joinpath(paths.diffs, fields[4])
            candidates = [i for i in eachindex(exceptions) if applies(exceptions[i], job)]
            status, took, remaining = explain(read(base * ".cpp.txt", String),
                                              read(base * ".port.txt", String),
                                              exceptions[candidates])
            used[candidates[took]] .= true
            if status === :different
                push!(findings, (job, base * ".diff", remaining))
            end
        end
        c[status] = get(c, status, 0) + 1
        status in (:identical, :excepted, :accepted, :different) && fields[3] == "changed" &&
            (c[:changed] = get(c, :changed, 0) + 1)
    end

    columns = [:identical, :excepted, :accepted, :different, :changed, :no_input,
               :unparsable, :invalid_input, :prefix_failed]
    println("Julia $VERSION, LLVM $(LLVM.version())")
    println(rpad("pass", 26), join(lpad.(string.(columns), 14)))
    summary = IOBuffer()
    for spec in PASS_SPECS
        haskey(counts, spec.name) || continue
        c = counts[spec.name]
        println(rpad(spec.name, 26), join(lpad.([get(c, k, 0) for k in columns], 14)))
        println(summary, join([minor(), spec.name, [get(c, k, 0) for k in columns]...], '\t'))
    end
    write(joinpath(paths.out, "summary.tsv"), take!(summary))
    isempty(skipped) || println("not in this Julia: ", join(skipped, ", "))
    println("`accepted`: a recorded deviation, not compared; `changed`: the C++ pass ",
            "changed the module (of the four before)")

    # a pass that was compared on nothing is a broken test, not a passing one
    uncompared = [name for (name, c) in counts
                  if sum(k -> get(c, k, 0), (:identical, :excepted, :different)) == 0]
    for name in sort(uncompared)
        println("no comparisons for $name")
    end
    for ((input, prefix), why) in sort(collect(prefix_failures))
        println("prefix $prefix failed on $input: $why")
    end

    for (i, e) in enumerate(exceptions)
        used[i] && continue
        # (inherited exceptions need not apply to the passes that inherit them)
        any(job -> e.pass == job.spec.name && applies(e, job), jobs) || continue
        println("unused exception for $(e.pass): input $(e.glob), ",
                e.action === :accept ? "accept" : "lines", " '$(e.lines.pattern)'")
    end
    if !isempty(findings)
        println("\n$(length(findings)) unexplained difference(s):")
        for (job, file, remaining) in findings
            println("\n=== ", job.key, " (", file, ")")
            opts.quiet && continue
            # what remains after the rewrites of the exceptions that apply
            lines = split(remaining, '\n')
            println(join(first(lines, 80), '\n'))
            length(lines) > 80 && println("[... $(length(lines) - 80) more lines]")
        end
    end
    return isempty(findings) && isempty(uncompared)
end

function main(args)
    opts = parse_args(args)
    if opts.worker
        worker(opts)
        return true
    end
    jobs, skipped = collect_jobs(opts)
    if opts.report
        isempty(opts.out) && error("--report needs --out")
    else
        isempty(opts.out) && (opts.out = mktempdir())
        mkpath(opts.out)
        paths = Paths(opts.out)
        rm(paths.results; force=true)
        rm(paths.diffs; force=true, recursive=true)
        rm(paths.log; force=true)
        touch(paths.results)
        supervise(opts, jobs)
    end
    println("results in ", opts.out)
    return report(opts, jobs, skipped)
end

abspath(PROGRAM_FILE) == abspath(@__FILE__) && exit(main(ARGS) ? 0 : 1)
