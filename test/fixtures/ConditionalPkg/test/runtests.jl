using Test
using ConditionalPkg

@test ConditionalPkg.value() == 42
@test get(ENV, "PKGEVAL_FAIL", "0") != "1"
