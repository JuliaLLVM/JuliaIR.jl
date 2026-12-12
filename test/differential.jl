module DifferentialHarnessTests
using Test
include("differential/run.jl")

@testset "differential normalization" begin
    function frame(; aligned=false, second=4)
        split("""
            define void @f() {
              %0 = call $(aligned ? "align 32 " : "")ptr @julia.new_gc_frame(i32 8)
              %1 = call ptr @julia.get_gc_frame_slot(ptr %0, i32 0)
              %2 = call ptr @julia.get_gc_frame_slot(ptr %0, i32 $second)
              store [4 x ptr] zeroinitializer, ptr %1
              store ptr null, ptr %2
              ret void
            }
            """, '\n')
    end
    function swapped(lines, second)
        out = copy(lines)
        out[3] = replace(out[3], "i32 0" => "i32 $second")
        out[4] = replace(out[4], "i32 $second" => "i32 0")
        out
    end

    # Equal-sized slots may exchange places if their uses follow the exchange.
    original = frame()
    @test canonical_frame_slots(original) == canonical_frame_slots(swapped(original, 4))

    # Moving a four-pointer store to slot 6 overflows an eight-pointer frame.
    # Comparing just the set of indices would miss this, even with extra alignment.
    for aligned in (false, true)
        original = frame(; aligned, second=6)
        @test canonical_frame_slots(original) != canonical_frame_slots(swapped(original, 6))
    end
    aligned = frame(; aligned=true)
    @test canonical_frame_slots(aligned) == aligned

    # The upstream padding fixture has equal-sized buffers at slots 6 and 14.
    padding = split("""
        define void @overaligned_gc_padding(<4 x ptr addrspace(10)> %0) {
          %2 = call align 64 ptr @julia.new_gc_frame(i32 18)
          %3 = call ptr @julia.get_gc_frame_slot(ptr %2, i32 14)
          %4 = call ptr @julia.get_gc_frame_slot(ptr %2, i32 6)
          %5 = call ptr @julia.get_pgcstack()
          call void @julia.push_gc_frame(ptr %2, i32 18)
          store <4 x ptr addrspace(10)> %0, ptr %3, align 64
          store <4 x ptr addrspace(10)> %0, ptr %4, align 64
          call void @aligned_short_root_array(ptr nonnull align 64 %3)
          call void @aligned_short_root_array(ptr nonnull align 64 %4)
          call void @julia.pop_gc_frame(ptr %2)
          ret void
        }""", '\n')
    exchanged = copy(padding)
    exchanged[7:10] = replace.(exchanged[7:10], "%3" => "%4", "%4" => "%3")
    @test padding != exchanged
    @test canonical_padding_fixture(padding) == canonical_padding_fixture(exchanged)
    for (old, new) in ("i32 18" => "i32 17", "i32 14" => "i32 15",
                       "<4 x ptr" => "<8 x ptr", "align 64" => "align 32")
        damaged = replace.(exchanged, old => new)
        @test canonical_padding_fixture(damaged) == damaged
        @test canonical_padding_fixture(damaged) != canonical_padding_fixture(padding)
    end
    extra_use = copy(exchanged)
    insert!(extra_use, 11, "  store ptr null, ptr %3")
    @test canonical_padding_fixture(extra_use) == extra_use
    @test canonical_padding_fixture([exchanged; "! error: unrelated"]) ==
          [canonical_padding_fixture(padding); "! error: unrelated"]

    original = ["!named = !{!2}", "!2 = !{!3, !\"literal !3\"}", "!3 = !{i32 1}"]
    renumbered = ["!named = !{!9}", "!8 = !{i32 1}", "!9 = !{!8, !\"literal !3\"}"]
    @test canonical_metadata_numbers(original) == canonical_metadata_numbers(renumbered)
    changed_string = replace.(renumbered, "literal !3" => "literal !8")
    @test canonical_metadata_numbers(original) != canonical_metadata_numbers(changed_string)
end

@testset "GC frame push order" begin
    load_first = [
        "define void @f(ptr %0, ptr %1) {",
        "  %2 = load ptr, ptr %0, align 8",
        "  %3 = getelementptr inbounds ptr, ptr %1, i32 1",
        "  store ptr %2, ptr %3, align 8, !tbaa !0",
        "  ret void", "}",
    ]
    gep_first = [load_first[1],
        "  %2 = getelementptr inbounds ptr, ptr %1, i32 1",
        "  %3 = load ptr, ptr %0, align 8",
        "  store ptr %3, ptr %2, align 8, !tbaa !0",
        load_first[5:end]...,
    ]
    @test canonical_frame_push(load_first) == load_first
    @test canonical_frame_push(gep_first) == load_first
    dependent = copy(gep_first)
    dependent[3] = replace(dependent[3], "ptr %0" => "ptr %2")
    @test canonical_frame_push(dependent) == dependent
    extra_use = copy(gep_first)
    insert!(extra_use, 5, "  call void @use(ptr %2)")
    @test canonical_frame_push(extra_use) == extra_use
    wrong_store = copy(gep_first)
    wrong_store[4] = "  store ptr %2, ptr %3, align 8, !tbaa !0"
    @test canonical_frame_push(wrong_store) == wrong_store
    changed_align = replace.(gep_first, "align 8" => "align 4")
    @test canonical_frame_push(changed_align) != load_first
    changed_metadata = replace.(gep_first, "!tbaa !0" => "!tbaa !1")
    @test canonical_frame_push(changed_metadata) != load_first
    volatile = replace.(gep_first, "load ptr" => "load volatile ptr")
    @test canonical_frame_push(volatile) != load_first
    @test canonical_frame_push(volatile)[2] == "  %2 = load volatile ptr, ptr %0, align 8"
end

@testset "thread pointer inbounds" begin
    port = ["define ptr @f() {",
            "  %1 = call ptr asm \"movq %fs:0, \$0\", \"=r\"()",
            "  %2 = getelementptr inbounds i8, ptr %1, i64 -8",
            "  %3 = getelementptr inbounds i8, ptr %2, i64 8",
            "  ret ptr %3", "}"]
    cpp = [port[1:2]; "  %2 = getelementptr i8, ptr %1, i64 -8"; port[4:end]]
    @test without_thread_pointer_inbounds(port) == cpp
    @test without_thread_pointer_inbounds(cpp) == cpp
    # only GEPs of the thread pointer, and only in its function
    other = [port[1]; "  %1 = load ptr, ptr @p, align 8"; port[3:end]]
    @test without_thread_pointer_inbounds(other) == other
    asm = [port[1]; "  %1 = call ptr asm \"lea x, \$0\", \"=r\"()"; port[3:end]]
    @test without_thread_pointer_inbounds(asm) == asm
    next = [port; "define ptr @g(ptr %0) {"; "  %1 = getelementptr inbounds i8, ptr %0, i64 -8";
            "  ret ptr %1"; "}"]
    @test without_thread_pointer_inbounds(next)[8] == next[8]
end

@testset "GC frame zero alignment" begin
    original = ["  %2 = alloca [20 x ptr], align 64",
                "  call void @llvm.memset.p0.i64(ptr align 16 %2, i8 0, i64 160, i1 true)"]
    aligned = [original[1], replace(original[2], "align 16" => "align 64")]
    @test canonical_frame_zero_alignment(aligned) == original
    @test canonical_frame_zero_alignment(original) == original
    for invalid in ([replace(aligned[1], "align 64" => "align 16"), aligned[2]],
                    [aligned[1], replace(aligned[2], "align 64" => "align 128")],
                    [aligned[1], replace(aligned[2], "%2" => "%3")],
                    [aligned[1], replace(aligned[2], "align 64" => "align 3")])
        @test canonical_frame_zero_alignment(invalid) == invalid
    end
    changed_size = [aligned[1], replace(aligned[2], "i64 160" => "i64 168")]
    @test canonical_frame_zero_alignment(changed_size) == changed_size
end

@testset "frame slot addresses" begin
    # an alloca (slot 0, used in two blocks), a tracked store (slot 1) and a colored root
    # (slot 2, stored twice), as Julia 1.12 and 1.14 place their addresses
    entry = split("""
        define void @f(ptr addrspace(10) %0, i1 %1) {
          %3 = call ptr @julia.new_gc_frame(i32 3)
          %4 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 0)
          %5 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 1)
          call void @julia.push_gc_frame(ptr %3, i32 3)
          %6 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 2)
          store ptr addrspace(10) %0, ptr %6, align 8
          call void @g(ptr %4)
          br i1 %1, label %7, label %9

        7:                                                ; preds = %2
          store ptr addrspace(10) %0, ptr %5, align 8
          store ptr addrspace(10) %0, ptr %4, align 8
          %8 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 2)
          store ptr addrspace(10) %0, ptr %8, align 8
          br label %9

        9:                                                ; preds = %7, %2
          call void @julia.pop_gc_frame(ptr %3)
          ret void
        }""", '\n')
    local_ = split("""
        define void @f(ptr addrspace(10) %0, i1 %1) {
          %3 = call ptr @julia.new_gc_frame(i32 3)
          %4 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 0)
          call void @julia.push_gc_frame(ptr %3, i32 3)
          %5 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 2)
          store ptr addrspace(10) %0, ptr %5, align 8
          call void @g(ptr %4)
          br i1 %1, label %6, label %10

        6:                                                ; preds = %2
          %7 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 0)
          %8 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 1)
          store ptr addrspace(10) %0, ptr %8, align 8
          store ptr addrspace(10) %0, ptr %7, align 8
          %9 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 2)
          store ptr addrspace(10) %0, ptr %9, align 8
          br label %10

        10:                                               ; preds = %6, %2
          call void @julia.pop_gc_frame(ptr %3)
          ret void
        }""", '\n')
    filter!(!isempty, entry)
    filter!(!isempty, local_)
    canonical = canonical_slot_addresses(entry)
    @test canonical == canonical_slot_addresses(local_)
    @test canonical_slot_addresses(canonical) == canonical
    # the alloca's address once after the frame, the others right before their stores
    @test canonical[3] == "  %4 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 0)"
    @test canonical[9] == "6: ; preds = %2"
    @test canonical[10] == "  %7 = call ptr @julia.get_gc_frame_slot(ptr %3, i32 1)"
    # the slots and their uses are still compared
    for (old, new) in ("i32 1)" => "i32 2)", "@g(ptr %4)" => "@g(ptr %5)",
                       "%0, ptr %7" => "null, ptr %7")
        @test canonical_slot_addresses(replace.(local_, old => new)) != canonical
    end
    # a missing store, and a store moved across a call
    @test canonical_slot_addresses(filter(!=("  store ptr addrspace(10) %0, ptr %8, align 8"),
                                          local_)) != canonical
    moved = copy(local_)
    moved[5:7] = moved[[7, 5, 6]]
    @test startswith(moved[5], "  call void @g")
    @test canonical_slot_addresses(moved) != canonical
    # unnamed types and quoted names can look like local values: such a module is left as is
    typed = ["%3 = type { ptr }"; local_]
    @test canonical_slot_addresses(typed) == typed
    quoted = replace.(local_, "@g(" => "@\"%3\"(")
    @test canonical_slot_addresses(quoted) == quoted
    plain = ["define void @h() {", "  ret void", "}"]
    @test canonical_slot_addresses(plain) == plain

    # resets at a safepoint in either order, as FinalLowerGC lowers the frame
    resets(first, second) = [
        "define void @r() {",
        "  %1 = alloca ptr, i32 4, align 16",
        "  %2 = getelementptr inbounds ptr, ptr %1, i32 $first",
        "  store ptr addrspace(10) null, ptr %2, align 8",
        "  %3 = getelementptr inbounds ptr, ptr %1, i32 $second",
        "  store ptr addrspace(10) null, ptr %3, align 8",
        "  call void @safepoint()",
        "  ret void", "}"]
    @test canonical_slot_addresses(resets(3, 2)) == resets(2, 3)
    @test canonical_slot_addresses(resets(2, 3)) == resets(2, 3)
    stored = replace.(resets(3, 2), "null, ptr %3" => "%0, ptr %3")
    @test canonical_slot_addresses(stored) == stored
end

@testset "accepted outputs verify" begin
    e = Recorded("P", "*", r".*", String[], "", "port", r"^  store ptr null", :accept, "", "", "")
    port = "define void @f() {\n  store ptr null, ptr @g, align 8\n  ret void\n}"
    cpp = "define void @f() {\n  ret void\n}"
    @test explain(cpp, port, [e])[1] === :accepted
    @test explain(cpp, port * "\n! invalid IR: bad", [e])[1] === :different
    @test explain(cpp * "\n! invalid IR: bad", port, [e])[1] === :different
    status = Recorded("P", "*", r".*", String[], "", "port", r"^! invalid IR: bad", :accept, "", "", "")
    @test explain(cpp, port * "\n! invalid IR: bad", [status])[1] === :accepted
    # a remark isn't a failure: accepting it doesn't accept invalid IR
    remark = Recorded("P", "*", r".*", String[], "", "port", r"^! remark ", :accept, "", "", "")
    @test explain(cpp, port * "\n! invalid IR: bad\n! remark passed P r in f: m", [remark])[1] === :different
end

@testset "overaligned padding fixture in pipelines" begin
    lines = ["define void @before() {", "  call void @f()", "  ret void", "}",
             "define void @overaligned_gc_padding(<4 x ptr> %0) {", "  %2 = alloca ptr, i32 20, align 64",
             "  ret void", "}",
             "define void @after() {", "  ret void", "}"]
    @test without_padding_fixture(lines) == [lines[1:4]; lines[9:11]]
    # the rest of the module is compared as it is
    changed = [l == "  call void @f()" ? "  call void @g()" : l for l in lines]
    @test without_padding_fixture(changed) != without_padding_fixture(lines)
    other = filter(!startswith("define void @overaligned"), lines)
    @test without_padding_fixture(other) == other
end

@testset "exception order" begin
    # canonicalizations see the lines as the other exceptions rewrote them, whatever the
    # order of the exceptions
    CANONICALIZATIONS["test"] = lines -> [l == "b" ? "c" : l for l in lines]
    canonicalize = Recorded("p", "*", r".*", String[], "", "both", r"", :canonicalize,
                            "test", "", "")
    rewrite = Recorded("p", "*", r".*", String[], "", "both", r"^a$", :replace, "b", "", "")
    for exceptions in ([canonicalize, rewrite], [rewrite, canonicalize])
        lines, used = rewritten("a", "cpp", exceptions)
        @test lines == ["c"]
        @test sort(used) == [1, 2]
    end
    delete!(CANONICALIZATIONS, "test")
end

@testset "GPU cleanup preparation" begin
    @dispose ctx=Context(; opaque_pointers=true) mod=parse(LLVM.Module, """
        declare void @julia.safepoint(ptr)
        declare void @device_call(ptr)
        define void @kernel(ptr %page) {
            call void @julia.safepoint(ptr %page)
            call void @device_call(ptr %page)
            call void @julia.safepoint(ptr %page)
            ret void
        }
        """) begin
        gpu_like!(mod)
        @test isempty(mod.functions["julia.safepoint"].uses)
        @test length(collect(mod.functions["device_call"].uses)) == 1
        @test isempty(JuliaIR.unsupported_constructs(mod.functions["kernel"],
                                                    JuliaIR.Dialect(VERSION)))
        run!(JuliaIR.LateGCCleanupPass(; ports=true), mod)
        @test length(collect(mod.functions["device_call"].uses)) == 1
        @test LLVM.verify(mod) === nothing
    end
end

end
