using {{{PKG}}}
using Test

@testset "hello" begin
    @test {{{PKG}}}.hello() == "Hello, World!"
end
