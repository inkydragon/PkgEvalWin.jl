using Test
using HelloPkg

@test HelloPkg.greet() == "hello from PkgEvalWin"
