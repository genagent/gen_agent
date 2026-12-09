defmodule GenAgent.Backends.Codex.ResumeStream do
  @moduledoc false

  alias CodexWrapper.{Command, Config, ExecResume, JsonLineEvent, Runner, Telemetry}

  @uuid ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i
  @marker_prefix "gen-agent-codex-resume-"
  @stale_after_seconds 3600
  @tool_paths ~w(/bin/bash /usr/bin/head /usr/bin/grep /bin/cat /usr/bin/tee /bin/sh /bin/mkdir)

  # Keep the CLI as the runner's target PID. BSD head can read past the prefix,
  # so classify a copy. Publish before draining it, since a descendant may
  # hold stderr open. The drain keeps tee forwarding without a broken pipe.
  @launch """
  marker=$1
  expected=$2
  head=$3
  grep=$4
  cat=$5
  tee=$6
  shift 6
  exec 3>"$marker"
  exec "$@" 2> >(
    "$tee" >(
      if "$head" -c 8192 | "$grep" -aFix -- "$expected" >/dev/null; then
        printf 1 >&3
      else
        printf 0 >&3
      fi
      "$cat" >/dev/null
    ) >&2
  ) 3>&-
  """

  def stream(resume, config, id, find_executable \\ &System.find_executable/1) do
    with true <- Runner.impl(config) in [Runner.Port, Runner.Forcola],
         true <- Regex.match?(@uuid, id),
         [bash, head, grep, cat, tee, sh, mkdir] <- Enum.map(@tool_paths, find_executable),
         true <- Enum.all?([bash, head, grep, cat, tee, sh, mkdir], &is_binary/1),
         binary when is_binary(binary) <- resolve_cli(config, find_executable) do
      capture(resume, config, id, %{
        launcher: bash,
        filters: [head, grep, cat, tee],
        mkdir: [sh, mkdir],
        binary: binary
      })
    else
      _ -> ExecResume.stream(resume, config)
    end
  end

  defp resolve_cli(config, find_executable) do
    opts = Config.stream_opts(config)
    directory = Path.expand(opts[:cd] || ".")

    config.binary
    |> executable_candidates(directory, opts)
    |> Enum.find_value(find_executable)
  end

  defp executable_candidates(binary, directory, opts) do
    if String.contains?(binary, "/") do
      [Path.absname(binary, directory)]
    else
      opts
      |> Keyword.get(:env, [])
      |> Enum.reduce(System.get_env("PATH"), fn
        {"PATH", path}, _previous -> path
        _entry, previous -> previous
      end)
      |> path_candidates(binary, directory)
    end
  end

  defp path_candidates(path, binary, directory) when is_binary(path) do
    path
    |> String.split(":")
    |> Enum.map(fn dir -> dir |> Path.join(binary) |> Path.absname(directory) end)
  end

  defp path_candidates(_path, _binary, _directory), do: []

  # Mirrors ExecResume.stream/2, including the wrapper's internal Command.stdin_opts/2,
  # Config.base_args/1 and Telemetry.exec_metadata/2. The conformance test
  # compares argv and stdin against the locked codex_wrapper release.
  defp capture(resume, config, id, tools) do
    Telemetry.span_stream(
      [:codex_wrapper, :stream],
      Telemetry.exec_metadata(:exec_resume, resume),
      fn ->
        Stream.resource(fn -> open_marker(tools.mkdir) end, &emit_marker/1, &close_marker/1)
        |> Stream.flat_map(fn
          {:ok, marker} -> stream_with_marker(resume, config, id, marker, tools)
          {:error, _} -> ExecResume.stream(resume, config)
        end)
      end
    )
  end

  defp open_marker([sh, mkdir]) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    root = System.tmp_dir!()
    dir = Path.join(root, @marker_prefix <> suffix)

    case System.cmd(sh, ["-c", ~s(umask 077; exec "$1" "$2"), "mkdir", mkdir, dir],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        sweep_markers(root, dir)
        {:open, Path.join(dir, "status")}

      _ ->
        {:error, :marker_unavailable}
    end
  end

  defp sweep_markers(root, new_dir) do
    cutoff = System.os_time(:second) - @stale_after_seconds

    with {:ok, %{uid: uid}} <- File.lstat(new_dir),
         {:ok, entries} <- File.ls(root) do
      for entry <- entries, String.starts_with?(entry, @marker_prefix) do
        remove_stale_marker(Path.join(root, entry), uid, cutoff)
      end
    end

    :ok
  end

  defp remove_stale_marker(dir, uid, cutoff) do
    case File.lstat(dir, time: :posix) do
      {:ok, %{type: :directory, uid: ^uid, mtime: mtime}} when mtime < cutoff ->
        remove_marker(Path.join(dir, "status"))

      _ ->
        :ok
    end
  end

  defp emit_marker({:open, marker}), do: {[{:ok, marker}], {:done, marker}}
  defp emit_marker({:error, _} = error), do: {[error], :done}
  defp emit_marker(state), do: {:halt, state}

  defp close_marker({_state, marker}) when is_binary(marker), do: remove_marker(marker)
  defp close_marker(_), do: :ok

  defp remove_marker(marker) do
    File.rm(marker)
    File.rmdir(Path.dirname(marker))
    :ok
  end

  defp stream_with_marker(resume, config, id, marker, tools) do
    expected =
      "Error: thread/resume: thread/resume failed: no rollout found for thread id #{id} (code -32600)"

    args = Config.base_args(config) ++ ExecResume.args(%{resume | json: true})

    args =
      ["-p", "-c", @launch, "codex-resume", marker, expected] ++
        tools.filters ++ [tools.binary | args]

    opts = Command.stdin_opts(resume, Config.stream_opts(config))

    config
    |> Runner.stream_lines(tools.launcher, args, opts, config.timeout)
    |> JsonLineEvent.parse_stream()
    |> Stream.transform(false, fn
      %CodexWrapper.StreamError{reason: {:exit_status, 1}} = error, false ->
        reason = if missing?(marker, 25), do: {:session_not_found, id}, else: error.reason
        {[%{error | reason: reason}], false}

      event, _seen_event ->
        {[event], true}
    end)
  end

  # The runner may observe the CLI exit before the stderr reader publishes.
  defp missing?(marker, attempts) do
    case File.read(marker) do
      {:ok, "1"} ->
        true

      {:ok, "0"} ->
        false

      _ when attempts > 0 ->
        Process.sleep(10)
        missing?(marker, attempts - 1)

      _ ->
        false
    end
  end
end
