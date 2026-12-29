using Test
using InventoryAllocationSimulator
using Aqua

const TEST_ROOT = @__DIR__
const requested = Set(string.(ARGS))

function include_tree(kind::String, path::String)
    if isempty(requested) || kind in requested
        for (root, _dirs, files) in walkdir(path)
            for file in sort(filter(name -> endswith(name, ".jl"), files))
                include(joinpath(root, file))
            end
        end
    end
end

@testset "Inventory Allocation Simulator" begin
    include_tree("unit", joinpath(TEST_ROOT, "unit"))
    include_tree("integration", joinpath(TEST_ROOT, "integration"))
    if isempty(requested) || "aqua" in requested
        @testset "Aqua quality checks" begin
            # Aqua 0.8.14 hits a precompile done.log error in persistent_tasks on Julia 1.12.
            Aqua.test_all(InventoryAllocationSimulator; stale_deps = false, persistent_tasks = VERSION < v"1.12")
        end
    end
end
