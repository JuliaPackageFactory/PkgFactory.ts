using Test

@testset "{{{PKG}}}" begin
    # Package tests. test/src mirrors src, and every file in it runs.
    for (dir, _, files) in walkdir(joinpath(@__DIR__, "src")), file in files
        endswith(file, ".jl") || continue
        path = joinpath(dir, file)
        @testset "$(relpath(path, @__DIR__))" begin
            include(path)
        end
    end

    # Quality checks. Each file is self-contained and can also be run on its own:
    #     julia --project=test --startup-file=no test/quality/aqua.jl
    include("quality/doctest.jl")
    include("quality/runic.jl")
    include("quality/explicit_imports.jl")
    include("quality/aqua.jl")
    if get(ENV, "JET_TEST", "true") == "true"
        include("quality/jet.jl")
    end
end
