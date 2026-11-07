using PkgEvalWin, Test
const PW = PkgEvalWin
function context(; kwargs...)
    values = (; package=Package(name="Example"), julia=nothing, attempt=1,
        requested_goal=:test, actual_goal=:test, installed=true, phase=:testing,
        exception=nothing, exitcode=UInt32(1), timed_out=false, log_limited=false,
        inactive=false, backend_error=nothing, log_path=abspath("log"), log="",
        evidence_path=pwd(), wall_duration=1., cpu_time=missing,
        peak_job_memory=missing, io_bytes=missing)
    ClassificationContext(; merge(values, (; kwargs...))...)
end
@testset "classification contract" begin
    @test default_classifier(context(timed_out=true)).retryable
    @test !default_classifier(context(timed_out=true, phase=:installing)).retryable
    @test default_classifier(context(exitcode=UInt32(0), installed=missing, phase=:starting)).reason == :protocol
    @test !default_classifier(context(log="ReadOnlyMemoryError")).retryable
    @test !default_classifier(context(log="OutOfMemoryError")).retryable
    @test !default_classifier(context(exitcode=UInt32(139))).retryable
    @test default_classifier(context(log="failed to clone from https://github.com/x/y: 操作超时")).retryable
    @test default_classifier(context(backend_error="launch failed: EAGAIN")).retryable
    @test !default_classifier(context(backend_error="Access is denied")).retryable
    for c in (context(), context(exitcode=UInt32(0), timed_out=true),
              context(exitcode=UInt32(0), inactive=true), context(exitcode=UInt32(0), log_limited=true),
              context(exitcode=UInt32(0), backend_error="broken"))
        @test_throws ArgumentError PW.checked_classification(c -> Classification(:test, missing, [], false), c)
    end
    @test PW.checked_classification(default_classifier, context(exitcode=UInt32(0), phase=:finished)).status == :test
end
