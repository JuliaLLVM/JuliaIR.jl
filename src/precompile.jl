# A precompilation workload: run the ports on the IR that Julia's code generator emits, the
# way `jlopt` and compilers that use the ports in-process do, so that their first run in a
# process doesn't compile them.

# A function whose IR has what Julia's passes work on: allocations that do and don't
# escape, a loop, a bounds check that throws, and an exception handler.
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

@setup_workload begin
    # the unoptimized IR of the running Julia, which is what its pipeline starts from (with
    # typed pointers on Julia 1.10, which parsing into an opaque-pointer context upgrades)
    code_llvm = Base.require(INTERACTIVE_UTILS).code_llvm
    ir = sprint(io -> code_llvm(io, workload_function, Tuple{Vector{Float64},Int};
                                raw=true, optimize=false, dump_module=true,
                                debuginfo=:none))

    @compile_workload begin
        # `jlopt` running Julia's pipeline, and one of the ports on its own
        for passes in ("julia<level=2>", "AllocOpt")
            jlopt(["-passes=$passes", "-map-julia-passes=1", "-S"];
                  stdin=IOBuffer(ir), stdout=IOBuffer())
        end
        # (not run, as it writes to stderr)
        precompile(jlopt_main, (Vector{String},))

        # the API that compilers use
        @dispose ctx=Context(; opaque_pointers=true) begin
            @dispose mod=parse(LLVM.Module, ir) begin
                optimize!(mod; ports=true)
            end
        end
    end

    # what the workload cached is specific to this process
    clear_caches!()
end
