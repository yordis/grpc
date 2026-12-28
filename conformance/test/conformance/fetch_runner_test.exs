defmodule Conformance.FetchRunnerTest do
  use ExUnit.Case, async: true

  setup do
    source = Path.expand("../../bin/fetch-runner", __DIR__)
    assert File.regular?(source), "the pinned runner fetcher is unavailable"

    dir = Path.join(System.tmp_dir!(), "grpc-runner-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    bin = Path.join(dir, "bin")
    fixture_bin = Path.expand("../fixtures/bin", __DIR__)
    File.mkdir_p!(bin)
    runner = Path.join(bin, "fetch-runner")
    File.cp!(source, runner)

    capture = Path.join(dir, "requested-url")

    %{dir: dir, runner: runner, capture: capture, fixture_bin: fixture_bin}
  end

  test "downloads the pinned v1.0.9 runner for this host", fixture do
    run_fetcher(fixture)

    assert File.regular?(fixture.capture), "the fetcher did not request the runner release"

    assert File.read!(fixture.capture) =~
             "/releases/download/v1.0.9/connectconformance-v1.0.9-"
  end

  test "rejects a corrupted cached runner before reusing it", fixture do
    cache = Path.join(fixture.dir, ".runner")
    cached_runner = Path.join(cache, "connectconformance")
    File.mkdir_p!(cache)
    File.write!(Path.join(cache, "VERSION"), "v1.0.9\n")

    File.write!(cached_runner, "tampered cached runner")
    File.chmod!(cached_runner, 0o755)

    {output, status} = run_fetcher(fixture)

    assert File.regular?(fixture.capture), "the corrupted cache bypassed the runner download"
    assert status != 0
    assert output =~ "CHECKSUM MISMATCH"
    refute File.exists?(cached_runner)
  end

  defp run_fetcher(fixture) do
    System.cmd("sh", [fixture.runner],
      env: [
        {"PATH", fixture.fixture_bin <> ":" <> System.get_env("PATH", "")},
        {"FETCH_RUNNER_CAPTURE", fixture.capture},
        {"TMPDIR", fixture.dir}
      ],
      stderr_to_stdout: true
    )
  end
end
