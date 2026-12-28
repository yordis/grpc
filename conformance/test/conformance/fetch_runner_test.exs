defmodule Conformance.FetchRunnerTest do
  use ExUnit.Case, async: true

  test "downloads the pinned v1.0.9 runner for this host" do
    source = Path.expand("../../bin/fetch-runner", __DIR__)
    assert File.regular?(source), "the pinned runner fetcher is unavailable"

    dir = Path.join(System.tmp_dir!(), "grpc-runner-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    bin = Path.join(dir, "bin")
    mock_bin = Path.join(dir, "mock-bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(mock_bin)
    runner = Path.join(bin, "fetch-runner")
    File.cp!(source, runner)

    capture = Path.join(dir, "requested-url")
    curl = Path.join(mock_bin, "curl")

    File.write!(curl, """
    #!/bin/sh
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -o) shift; output="$1" ;;
        https://*) url="$1" ;;
      esac
      shift
    done
    printf '%s' "$url" > "$FETCH_RUNNER_CAPTURE"
    printf 'corrupted archive' > "$output"
    """)

    File.chmod!(curl, 0o755)

    System.cmd("sh", [runner],
      env: [
        {"PATH", mock_bin <> ":" <> System.get_env("PATH", "")},
        {"FETCH_RUNNER_CAPTURE", capture},
        {"TMPDIR", dir}
      ],
      stderr_to_stdout: true
    )

    assert File.regular?(capture), "the fetcher did not request the runner release"
    assert File.read!(capture) =~ "/releases/download/v1.0.9/connectconformance-v1.0.9-"
  end
end
