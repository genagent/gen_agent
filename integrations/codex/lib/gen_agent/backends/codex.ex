defmodule GenAgent.Backends.Codex do
  @moduledoc """
  `GenAgent.Backend` implementation backed by `CodexWrapper`.

  Fresh and resumed commands pass `-` as the final CLI argument and
  deliver the prompt on stdin. The bundled runners use a temporary
  prompt file and need a writable temporary directory. This backend
  translates NDJSON as it arrives so `handle_stream_event/2` can observe
  progress during a turn.

  ## Session continuation

  Pass `resume: id` to `GenAgent.start_agent/2` to continue a stored Codex
  thread on the first turn. This portable option requires
  `gen_agent` core 0.13.0 or later.

  Codex reports its persistent thread identifier as `thread_id` in the
  first `thread.started` event of a turn, not in the terminal
  `turn.completed` event. The `EventTranslator` captures it and
  injects it into the `:result` event as `session_id`. Under GenAgent,
  `prompt/3` checkpoints the raw ID at `thread.started`, before a terminal
  event or interruption. This backend's `update_session/2` records a
  successful result on the session struct, and the
  next turn is dispatched via `ExecResume` with that id.

  `reset_session/1` (called by `GenAgent.reset_session/2` while the agent is
  idle) clears the thread id and usage baseline, so the next turn starts a
  new Codex thread with `Exec`. Earlier threads remain in Codex's own
  history.

  ## Usage

  Codex reports `turn.completed.usage` as the thread's running total,
  including on resumed turns. The session keeps the previous completed
  total, and `:usage` events carry the increase since then for the five
  counters Codex reports (`input_tokens`, `output_tokens`,
  `cached_input_tokens`, `cache_write_input_tokens`,
  `reasoning_output_tokens`). Sessions from `start_session/1` start from
  zero. Sessions from `resume_session/2` have no known total, so the
  first completed turn reports no usage and only records the total.
  A counter that is missing or decreased (thread reset) produces no delta
  for that turn, and the new total becomes the baseline. A failed or
  interrupted turn does not update the baseline, so its consumption is
  included in the next successful delta.

  In per-turn mode, GenAgent cancels its prompt task on interrupt, watchdog,
  stop, or agent death. The default Port runner closes pipes without
  guaranteeing that the CLI and its subprocesses have exited. Choose a
  runner with process-group termination when OS-level settlement is required.

  ## Duplex mode

  Pass `mode: :duplex` to use `codex app-server` with codex_wrapper 0.13
  or later. The agent owns one app-server session, started on its first
  prompt. An interrupted turn has up to 10 seconds to settle before the
  next prompt fails and recycles the process. The holder keeps this
  deadline across prompt watchdog timeouts and recycles an overdue
  process at checkout. A turn-start response timeout also recycles the process. After an exit or recycle, the next
  prompt resumes the checkpointed thread. Reset closes the process and
  clears the thread, and agent exit closes it.

  The wrapper declines approval requests by default. Set
  `approval_policy: :never` to prevent requests. Duplex mode uses a
  same-thread `error` notification without a turn ID as a failure fallback
  after acceptance. The first accepted turn after an interrupt uses
  turn-scoped error notifications because delayed errors can belong to
  the interrupted turn.

  Tool events use snake_case for top-level payload keys and keep the
  original app-server item under `:raw`. A turn with no token usage
  notification keeps the previous usage baseline.

  ## Options accepted by `start_session/1`

  Duplex mode always uses the wrapper's duplex adapter. Streaming runner
  settings in the application's `:codex_wrapper` configuration apply
  to per-turn mode. Duplex rejects `:runner`, `:timeout`,
  `:idle_timeout_ms`, `:exec_fn`, `:skip_git_repo_check`, `:full_auto`,
  `:dangerously_bypass_approvals_and_sandbox`, `:ignore_user_config`,
  `:profile`, `:verbose`, `:cd`, `:add_dirs`, `:search`, and `:ephemeral`
  with `{:error, {:conflicting_options, [:mode, key]}}` when enabled.
  Use GenAgent's watchdog for turn deadlines. Configuration overrides
  and feature flags are set at app-server startup.

  The default mode is `:per_turn`. The test-only `:duplex_start_fn`
  accepts a 1-arity function and requires duplex mode.

  Config-level (forwarded to `CodexWrapper.Config.new/1`):

    * `:runner` selects a streaming runner for this agent. An explicit
      runner must implement `stream_lines/4`. The `:forcola` alias requires
      the optional Forcola runner to be available.
    * `:release_env` controls inheritance of release boot variables.
      `:scrub` (the default) removes them and release PATH entries when
      `RELEASE_ROOT` is set. `:inherit` preserves them. Explicit `:env`
      entries apply after this policy.
    * `:binary`, `:working_dir` (deprecated alias `:cwd`), `:env`, `:timeout`,
      `:idle_timeout_ms`. `:timeout` bounds the whole CLI turn;
      `:idle_timeout_ms` bounds gaps between output frames and defaults to
      300,000 ms; `:infinity` removes that bound. `:env` names and values are
      strings or charlists, and a value of `false` unsets the variable.
      Without `:timeout`, the Forcola runner uses a one-hour
      whole-run default; GenAgent's watchdog may end the turn earlier.

  Exec-level (forwarded to `CodexWrapper.Exec`):

    * `:model`, `:sandbox`, `:approval_policy`, `:full_auto`,
      `:dangerously_bypass_approvals_and_sandbox`, `:skip_git_repo_check`,
      `:ignore_user_config`, `:profile`,
      `:config_overrides`, `:enabled_features`, `:disabled_features`,
      `:images`, `:output_schema`

  Options that cannot be preserved on `exec resume` (`:cd`,
  `:add_dirs`, `:search`, `:ephemeral`) are rejected by
  `start_session/1` when enabled. Use `:working_dir` / `:cwd` for a directory that
  persists across turns. The CLI has no global `--verbose` flag, so
  `verbose: true` is also rejected. Explicit `false` values remain accepted as
  no-ops. Session options are translated into supported
  resume arguments; `:sandbox` and `:approval_policy` use config
  overrides because resume does not accept their exec flags.
  `:ignore_user_config` applies to both fresh and resumed turns. The CLI
  applies `:profile` only when starting a fresh thread with `exec`.
  Sessions started with `resume: id` do not apply the profile until a fresh
  thread is started, for example after `GenAgent.reset_session/2`.
  Invalid `:sandbox` and `:working_dir` values return
  `{:error, {:invalid_option, key, value}}` at session startup.

  Backend-only (never forwarded to the CLI):

    * `:exec_fn` -- a 2-arity function `(prompt, session) -> {:ok,
      Enumerable.t()} | {:error, term()}` that replaces the default
      `Exec`/`ExecResume` dispatch. Intended for tests.
    * `:response_text` -- `:all_messages` (default) or `:final_message`.
      Selects what `GenAgent.Response.text` holds for a successful turn.
      See [Response text](#module-response-text).

  ## Response text

  Codex emits one `agent_message` item per assistant message, so a turn
  that narrates before answering produces several `:text` events. By
  default (`response_text: :all_messages`) the terminal `:result` carries
  no text and `GenAgent.Response.text` joins every message with a blank
  line, exactly as before.

  With `response_text: :final_message`, a successful `turn.completed`
  puts the text of the last completed `agent_message` of that turn into
  the terminal `:result` as `:text`, so `Response.text` holds only the
  final message. This is useful when the final message is structured
  output (for example JSON requested via `:output_schema`) and earlier
  commentary would break parsing. Exact semantics:

    * The option changes `Response.text`. Message events still reach
      `handle_stream_event/2` and are retained in `Response.events`.
      Duplex mode buffers deltas so the completed item's text takes
      precedence. It emits buffered text at turn completion for an item
      that only produced deltas. Core versions that expose `Response.final_message`
      derive it from the same terminal text.
    * The last message wins even when its text is empty: an empty final
      `agent_message` yields `""`.
    * A successful turn with no `agent_message` yields `""`.
    * Text is tracked per turn. A resumed turn never reports a message
      from an earlier turn.
    * Failed turns are unchanged and still return `{:error, reason}`.
      Usage deltas and thread checkpointing are unaffected.
    * The option is validated at `start_session/1` and `resume_session/2`.
      `nil` means the default. Any other value returns
      `{:error, {:invalid_option, :response_text, value}}` before the CLI
      is called. A resumed session keeps the mode.

  Codex has no equivalent of Claude's `--system-prompt`; if you need
  system-level instructions, pass them via `AGENTS.md` in the working
  directory or through Codex's configuration layer.
  Unknown keys return `{:error, {:unknown_option, key}}`; known unsupported
  system prompt and output cap options return `{:error, {:unsupported_option, key}}`.

  `options_schema/0` describes every accepted key for hosts, marking the
  host- and backend-managed ones `internal: true` and those that affect
  endpoints, credentials, executed code, files or permissions
  `sensitive: true`.
  Options that can carry credentials are marked `secret: true`.

  `check_options/1` runs the same checks as `start_session/1` without
  starting a session. Values of the wrong type return
  `{:error, {:invalid_option, key, value}}` (`:invalid` in place of an
  `:env` value), and `:exec_fn`, when given, must be a 2-arity function.
  A `nil` exec-level option is treated as unset.
  """

  @behaviour GenAgent.Backend

  require Logger

  alias CodexWrapper.{Config, DuplexSession, Exec, ExecResume, Runner}
  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Codex.{Duplex, DuplexEventTranslator, EventTranslator, ResumeStream}
  @compile {:no_warn_undefined, [Error, DuplexSession]}

  @config_keys [:binary, :working_dir, :env, :timeout, :idle_timeout_ms, :runner, :release_env]
  @unsupported_resume_keys [:cd, :add_dirs, :search, :ephemeral]
  @exec_keys [
    :model,
    :sandbox,
    :approval_policy,
    :full_auto,
    :dangerously_bypass_approvals_and_sandbox,
    :skip_git_repo_check,
    :ignore_user_config,
    :profile,
    :config_overrides,
    :enabled_features,
    :disabled_features,
    :images,
    :output_schema
  ]

  @response_text_modes [:all_messages, :final_message]
  @sandbox_modes [:read_only, :workspace_write, :danger_full_access]
  @approval_policies [:untrusted, :on_request, :never]
  # Accepted only as no-ops when false or nil.
  @noop_keys [:ephemeral, :verbose]
  # Accepted by start_session/1 but handled before the config/exec split.
  @backend_keys [:cwd, :exec_fn, :response_text, :mode, :duplex_start_fn]
  @duplex_conflicts [
    :runner,
    :timeout,
    :idle_timeout_ms,
    :exec_fn,
    :full_auto,
    :dangerously_bypass_approvals_and_sandbox,
    :skip_git_repo_check,
    :ignore_user_config,
    :profile,
    :verbose
    | @unsupported_resume_keys
  ]
  # Every key start_session/1 accepts; options_schema/0 must describe each.
  @accepted_keys @config_keys ++ @exec_keys ++ @backend_keys ++ @noop_keys
  @unsupported_keys [
    :system_prompt,
    :system,
    :instructions,
    :max_tokens,
    :max_output_tokens,
    :verbose
  ]

  @string_keys [:binary, :working_dir, :cwd, :model, :profile, :output_schema]
  @boolean_keys [
    :full_auto,
    :dangerously_bypass_approvals_and_sandbox,
    :skip_git_repo_check,
    :ignore_user_config
  ]
  @string_list_keys [:config_overrides, :enabled_features, :disabled_features, :images]

  @release_env_modes [:scrub, :inherit]

  @options_schema [
    binary: {:string, nil, "Path to the Codex CLI."},
    working_dir: {:string, nil, "Directory the CLI runs in."},
    cwd: {:string, nil, "Deprecated alias for working_dir."},
    runner: {:atom, nil, "Streaming runner module, or a built-in runner alias."},
    release_env:
      {:atom, @release_env_modes, "Whether to scrub or inherit release boot variables."},
    env: {[:string_pairs, :map], nil, "Environment variables by name."},
    timeout: {:integer, nil, "Whole-turn CLI timeout in milliseconds."},
    idle_timeout_ms:
      {[:integer, :atom], [:infinity],
       "Maximum gap between output frames in milliseconds, or :infinity for no limit."},
    model: {:string, nil, "Model name."},
    sandbox: {:atom, @sandbox_modes, "Sandbox policy for model-run commands."},
    approval_policy: {:atom, @approval_policies, "When the CLI asks for approval."},
    full_auto: {:boolean, nil, "Run with the CLI's full-auto preset."},
    dangerously_bypass_approvals_and_sandbox:
      {:boolean, nil, "Skip all approvals and sandboxing."},
    skip_git_repo_check: {:boolean, nil, "Allow running outside a git repository."},
    ignore_user_config: {:boolean, nil, "Do not load the user's Codex configuration."},
    profile: {:string, nil, "Configuration profile, applied to the first turn only."},
    config_overrides: {:list, nil, "key=value configuration overrides."},
    enabled_features: {:list, nil, "Feature flags to enable."},
    disabled_features: {:list, nil, "Feature flags to disable."},
    images: {:list, nil, "Image paths sent with every turn."},
    output_schema: {:string, nil, "Path to a JSON Schema file for the final answer."},
    response_text:
      {:atom, @response_text_modes, "Which agent messages make up the response text."},
    ephemeral: {:boolean, nil, "Cannot be enabled: the backend resumes threads."},
    verbose: {:boolean, nil, "Cannot be enabled: the CLI has no verbose flag."},
    mode:
      {:atom, [:per_turn, :duplex], "Whether to run one CLI per turn or reuse an app-server."},
    duplex_start_fn: {:any, nil, "1-arity function replacing the duplex launch, for tests."},
    exec_fn: {:any, nil, "2-arity function replacing the CLI dispatch, for tests."}
  ]

  # Set by the backend or the host, never by users.
  @internal_keys [:exec_fn, :duplex_start_fn | @noop_keys]

  # Affect endpoints, credentials, code that runs, files accessed or permissions.
  @secret_options [:config_overrides, :env]
  @sensitive_keys [
    :binary,
    :working_dir,
    :cwd,
    :env,
    :runner,
    :release_env,
    :sandbox,
    :approval_policy,
    :full_auto,
    :dangerously_bypass_approvals_and_sandbox,
    :skip_git_repo_check,
    :ignore_user_config,
    :profile,
    :config_overrides,
    :enabled_features,
    :disabled_features,
    :images,
    :output_schema
  ]

  defstruct [
    :config,
    :exec_opts,
    :exec_fn,
    :duplex,
    thread_id: nil,
    usage_total: %{},
    response_text: :all_messages
  ]

  @type t :: %__MODULE__{
          config: Config.t(),
          exec_opts: keyword(),
          exec_fn: (String.t(), t() -> {:ok, Enumerable.t()} | {:error, term()}),
          duplex: pid() | nil,
          thread_id: String.t() | nil,
          usage_total: EventTranslator.usage_total(),
          response_text: EventTranslator.response_text()
        }

  # Older supported core versions do not declare this optional callback.
  if {:options_schema, 0} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def options_schema do
    Enum.map(@options_schema, fn {name, {type, values, doc}} ->
      {name,
       %{
         type: type,
         values: values,
         doc: doc,
         internal: name in @internal_keys,
         nullable: name not in [:exec_fn, :duplex_start_fn],
         sensitive: name in @sensitive_keys,
         secret: name in @secret_options
       }}
    end)
  end

  @doc false
  def __option_keys__, do: @accepted_keys

  @impl GenAgent.Backend
  def start_session(opts) do
    with :ok <- check_options(opts) do
      if opts[:cwd], do: Logger.warning(":cwd is deprecated; use :working_dir")

      {mode, opts} = Keyword.pop(opts, :mode)
      {start_fn, opts} = Keyword.pop(opts, :duplex_start_fn)
      {exec_fn, opts} = Keyword.pop(opts, :exec_fn, &default_exec/2)
      {response_text, opts} = Keyword.pop(opts, :response_text)
      opts = opts |> normalize_cwd() |> drop_disabled_options()
      opts = if mode == :duplex, do: Keyword.drop(opts, @duplex_conflicts), else: opts
      {config_opts, exec_opts} = Keyword.split(opts, @config_keys)

      config_opts =
        Enum.reject(config_opts, fn {key, value} ->
          key in [:runner, :release_env] and is_nil(value)
        end)

      with {:ok, duplex} <- start_duplex(mode, start_fn) do
        {:ok,
         %__MODULE__{
           config: Config.new(config_opts),
           exec_opts: Enum.reject(exec_opts, fn {_key, value} -> is_nil(value) end),
           exec_fn: exec_fn,
           duplex: duplex,
           usage_total: EventTranslator.zero_usage_total(),
           response_text: response_text || :all_messages
         }}
      end
    end
  end

  defp start_duplex(:duplex, start_fn) do
    if Code.ensure_loaded?(DuplexSession) do
      Duplex.start(self(), start_fn || (&DuplexSession.start_link/1))
    else
      {:error, {:unsupported_option, :mode}}
    end
  end

  defp start_duplex(_mode, _start_fn), do: {:ok, nil}

  # Older supported core versions do not declare this optional callback.
  if {:check_options, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def check_options(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- check_mode(opts),
           :ok <- check_keys(opts),
           :ok <- validate_approval_policy(opts[:approval_policy]),
           :ok <- validate_sandbox(opts[:sandbox]),
           :ok <- validate_working_dir(Keyword.get(opts, :working_dir, opts[:cwd])),
           :ok <- validate_response_text(opts[:response_text]) do
        check_types(opts)
      end
    else
      {:error, {:invalid_options, redact_secret_entries(opts)}}
    end
  end

  @impl GenAgent.Backend
  def prompt(%__MODULE__{} = session, prompt) when is_binary(prompt) do
    do_prompt(session, prompt, nil)
  end

  # Older supported core versions do not declare these optional callbacks.
  if {:prompt, 3} in GenAgent.Backend.behaviour_info(:callbacks), do: @impl(GenAgent.Backend)

  def prompt(%__MODULE__{} = session, prompt, %{checkpoint: checkpoint})
      when is_binary(prompt) and is_function(checkpoint, 1) do
    do_prompt(session, prompt, checkpoint)
  end

  defp do_prompt(%{duplex: holder} = session, prompt, checkpoint) when is_pid(holder) do
    checkpoint = &checkpoint_present_id(&1, checkpoint)
    opts = session.exec_opts

    start_opts = [
      config: session.config,
      thread_id: session.thread_id,
      thread_params: duplex_thread_params(session),
      extra_args: duplex_extra_args(opts),
      stderr_capture_bytes: 0
    ]

    with {:ok, input, params} <- duplex_turn(prompt, opts, session.config),
         {:ok, pid, interrupted?} <- Duplex.checkout(holder, start_opts, self()),
         %{"thread" => %{"id" => thread_id}} = thread <- DuplexSession.thread(pid),
         :ok <- checkpoint.(thread_id) do
      stream =
        holder
        |> Duplex.stream({pid, interrupted?}, input, params, thread_id, checkpoint)
        |> DuplexEventTranslator.translate(thread_id, thread["model"], session)

      {:ok, stream, %{session | thread_id: thread_id}}
    else
      {:error, reason} -> {:error, EventTranslator.backend_error(reason)}
    end
  catch
    :exit, _reason -> {:error, backend_error({:duplex_closed, :session_down})}
  end

  defp do_prompt(session, prompt, checkpoint) do
    case session.exec_fn.(prompt, session) do
      {:ok, json_events} ->
        stream =
          json_events
          |> Stream.each(&checkpoint_raw(&1, checkpoint))
          |> EventTranslator.translate_stream(
            usage_baseline: session.usage_total,
            response_text: session.response_text,
            requested_model: session.exec_opts[:model]
          )

        {:ok, stream, session}

      {:error, reason} ->
        {:error, backend_error(reason)}
    end
  rescue
    e -> {:error, backend_error({:exec_fn_raised, Exception.message(e)})}
  end

  defp duplex_thread_params(session) do
    %{}
    |> put_protocol("cwd", expand_working_dir(session.config.working_dir))
    |> put_protocol("sandbox", kebab_case(session.exec_opts[:sandbox]))
    |> Map.merge(duplex_model_params(session.exec_opts))
  end

  defp duplex_extra_args(opts) do
    for {key, flag} <- [
          config_overrides: "--config",
          enabled_features: "--enable",
          disabled_features: "--disable"
        ],
        value <- opts[key] || [],
        do: flag <> "=" <> value
  end

  defp duplex_turn(prompt, opts, config) do
    images =
      for name <- opts[:images] || [] do
        %{"type" => "localImage", "path" => Path.expand(name, config.working_dir || File.cwd!())}
      end

    with {:ok, schema} <- read_output_schema(opts[:output_schema], config.working_dir) do
      params = put_protocol(duplex_model_params(opts), "outputSchema", schema)
      {:ok, [%{"type" => "text", "text" => prompt} | images], params}
    end
  end

  defp read_output_schema(nil, _cwd), do: {:ok, nil}

  defp read_output_schema(path, cwd) do
    with {:ok, json} <- File.read(Path.expand(path, cwd || File.cwd!())),
         {:ok, %{} = schema} <- Jason.decode(json) do
      {:ok, schema}
    else
      _ -> {:error, {:invalid_output_schema, :unreadable_or_invalid}}
    end
  end

  defp duplex_model_params(opts) do
    %{}
    |> put_protocol("model", opts[:model])
    |> put_protocol("approvalPolicy", kebab_case(opts[:approval_policy]))
  end

  defp expand_working_dir(nil), do: nil
  defp expand_working_dir(cwd), do: Path.expand(cwd)

  defp kebab_case(nil), do: nil
  defp kebab_case(value), do: value |> Atom.to_string() |> String.replace("_", "-")

  defp put_protocol(params, _key, nil), do: params
  defp put_protocol(params, key, value), do: Map.put(params, key, value)

  defp backend_error(reason) do
    if Code.ensure_loaded?(Error),
      do: Error.normalize(:codex, reason),
      else: reason
  end

  @impl GenAgent.Backend
  def update_session(%__MODULE__{} = session, data) when is_map(data) do
    session =
      case data do
        %{session_id: sid} when is_binary(sid) -> %{session | thread_id: sid}
        _ -> session
      end

    case data do
      %{usage_total: %{} = total} -> %{session | usage_total: total}
      _ -> session
    end
  end

  def update_session(%__MODULE__{} = session, _data), do: session

  if {:checkpoint_session, 2} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def checkpoint_session(%__MODULE__{} = session, sid), do: %{session | thread_id: sid}

  if {:reset_session, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def reset_session(%__MODULE__{} = session) do
    with :ok <- if(session.duplex, do: Duplex.reset(session.duplex), else: :ok) do
      {:ok, %{session | thread_id: nil, usage_total: EventTranslator.zero_usage_total()}}
    end
  end

  @impl GenAgent.Backend
  def resume_session(session_id, opts) when is_binary(session_id) do
    case start_session(opts) do
      {:ok, session} -> {:ok, %{session | thread_id: session_id, usage_total: %{}}}
      {:error, _} = error -> error
    end
  end

  @impl GenAgent.Backend
  def terminate_session(%__MODULE__{duplex: pid}) when is_pid(pid), do: Duplex.stop(pid)
  def terminate_session(%__MODULE__{}), do: :ok

  defp checkpoint_raw(_event, nil), do: :ok

  defp checkpoint_raw(%{event_type: "thread.started", data: %{"thread_id" => id}}, checkpoint),
    do: checkpoint_present_id(id, checkpoint)

  defp checkpoint_raw(%{event_type: type, data: %{"thread_id" => id}}, checkpoint)
       when type in ["turn.completed", "turn.failed", "error"],
       do: checkpoint_present_id(id, checkpoint)

  defp checkpoint_raw(_event, _checkpoint), do: :ok

  defp checkpoint_present_id(_id, nil), do: :ok
  defp checkpoint_present_id(nil, _checkpoint), do: :ok

  defp checkpoint_present_id(id, checkpoint) do
    case checkpoint.(id) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "Codex session checkpoint rejected: #{reason}"
    end
  end

  # ---------------------------------------------------------------------------
  # Default exec_fn -- routes between Exec and ExecResume based on thread_id
  # ---------------------------------------------------------------------------

  defp default_exec(prompt, %__MODULE__{thread_id: nil} = session) do
    exec = build_exec(prompt, session.exec_opts)
    {:ok, Exec.stream(exec, session.config)}
  end

  defp default_exec(prompt, %__MODULE__{thread_id: tid} = session) when is_binary(tid) do
    resume = build_exec_resume(tid, prompt, session.exec_opts)
    {:ok, ResumeStream.stream(resume, session.config, tid)}
  end

  defp build_exec(prompt, exec_opts) do
    Enum.reduce(exec_opts, Exec.new(prompt), fn
      {:model, v}, e ->
        Exec.model(e, v)

      {:sandbox, v}, e ->
        Exec.sandbox(e, v)

      {:approval_policy, v}, e ->
        Exec.approval_policy(e, v)

      {:full_auto, true}, e ->
        Exec.full_auto(e)

      {:dangerously_bypass_approvals_and_sandbox, true}, e ->
        Exec.dangerously_bypass_approvals_and_sandbox(e)

      {:skip_git_repo_check, true}, e ->
        Exec.skip_git_repo_check(e)

      {:ignore_user_config, true}, e ->
        Exec.ignore_user_config(e)

      {:profile, v}, e ->
        Exec.profile(e, v)

      {:config_overrides, v}, e ->
        Enum.reduce(v, e, &Exec.config(&2, &1))

      {:enabled_features, v}, e ->
        Enum.reduce(v, e, &Exec.enable(&2, &1))

      {:disabled_features, v}, e ->
        Enum.reduce(v, e, &Exec.disable(&2, &1))

      {:images, v}, e ->
        Enum.reduce(v, e, &Exec.image(&2, &1))

      {:output_schema, v}, e ->
        Exec.output_schema(e, v)

      _other, e ->
        e
    end)
  end

  defp build_exec_resume(thread_id, prompt, exec_opts) do
    resume =
      ExecResume.new()
      |> ExecResume.session_id(thread_id)
      |> ExecResume.prompt(prompt)

    resume =
      Enum.reduce(exec_opts, resume, fn
        {:model, v}, r ->
          ExecResume.model(r, v)

        {:sandbox, v}, r ->
          ExecResume.sandbox(r, v)

        {:full_auto, true}, r ->
          ExecResume.full_auto(r)

        {:dangerously_bypass_approvals_and_sandbox, true}, r ->
          ExecResume.dangerously_bypass_approvals_and_sandbox(r)

        {:skip_git_repo_check, true}, r ->
          ExecResume.skip_git_repo_check(r)

        {:ignore_user_config, true}, r ->
          ExecResume.ignore_user_config(r)

        {:config_overrides, values}, r ->
          Enum.reduce(values, r, &ExecResume.config(&2, &1))

        {:enabled_features, values}, r ->
          Enum.reduce(values, r, &ExecResume.enable(&2, &1))

        {:disabled_features, values}, r ->
          Enum.reduce(values, r, &ExecResume.disable(&2, &1))

        {:images, values}, r ->
          Enum.reduce(values, r, &ExecResume.image(&2, &1))

        {:output_schema, value}, r ->
          ExecResume.output_schema(r, value)

        _other, r ->
          r
      end)

    case exec_opts[:approval_policy] do
      nil -> resume
      policy -> ExecResume.approval_policy(resume, policy)
    end
  end

  defp normalize_cwd(opts) do
    case Keyword.pop(opts, :cwd) do
      {nil, rest} ->
        rest

      {cwd, rest} ->
        Keyword.put_new(rest, :working_dir, cwd)
    end
  end

  defp drop_disabled_options(opts) do
    Enum.reject(opts, fn {key, value} ->
      key in @noop_keys and value in [false, nil]
    end)
  end

  defp check_mode(opts) do
    case opts[:mode] do
      :duplex ->
        Enum.find_value(opts, :ok, &duplex_option_error/1)

      mode when mode in [nil, :per_turn] ->
        if Keyword.has_key?(opts, :duplex_start_fn),
          do: {:error, {:conflicting_options, [:mode, :duplex_start_fn]}},
          else: :ok

      mode ->
        {:error, {:invalid_option, :mode, mode}}
    end
  end

  defp duplex_option_error({key, value}) do
    if key in @duplex_conflicts and not duplex_noop?(key, value),
      do: {:error, {:conflicting_options, [:mode, key]}}
  end

  defp duplex_noop?(:exec_fn, _value), do: false
  defp duplex_noop?(_key, nil), do: true
  defp duplex_noop?(key, false) when key in @boolean_keys or key in @noop_keys, do: true
  defp duplex_noop?(:search, false), do: true
  defp duplex_noop?(:add_dirs, []), do: true
  defp duplex_noop?(_key, _value), do: false

  defp check_keys(opts) do
    Enum.find_value(opts, :ok, fn {key, value} -> key_error(key, value) end)
  end

  defp key_error(key, value) when key in @noop_keys and value in [false, nil], do: nil
  defp key_error(key, _value) when key in @accepted_keys and key not in @noop_keys, do: nil

  defp key_error(key, _value) when key in @unsupported_resume_keys,
    do: {:error, {:unsupported_resume_option, key}}

  defp key_error(key, _value) when key in @unsupported_keys,
    do: {:error, {:unsupported_option, key}}

  defp key_error(key, _value), do: {:error, {:unknown_option, key}}

  defp check_types(opts) do
    Enum.find_value(opts, :ok, fn {key, value} ->
      if not valid_type?(key, value), do: invalid_type(key, value)
    end)
  end

  defp invalid_type(key, _value) when key in @secret_options,
    do: {:error, {:invalid_option, key, :invalid}}

  defp invalid_type(key, value), do: {:error, {:invalid_option, key, value}}

  defp redact_secret_entries([{key, _value} | rest]) when key in @secret_options,
    do: [{key, :invalid} | redact_secret_entries(rest)]

  defp redact_secret_entries([entry | rest]), do: [entry | redact_secret_entries(rest)]
  defp redact_secret_entries(tail), do: tail

  defp valid_type?(:duplex_start_fn, value), do: is_function(value, 1)
  defp valid_type?(:exec_fn, value), do: is_function(value, 2)
  defp valid_type?(_key, nil), do: true
  defp valid_type?(key, value) when key in @string_keys, do: is_binary(value)
  defp valid_type?(key, value) when key in @boolean_keys, do: is_boolean(value)

  defp valid_type?(key, value) when key in @string_list_keys,
    do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp valid_type?(:runner, :forcola), do: valid_type?(:runner, Runner.Forcola)

  defp valid_type?(:runner, runner) when is_atom(runner) do
    module = Runner.resolve(runner)
    Code.ensure_loaded?(module) and function_exported?(module, :stream_lines, 4)
  end

  defp valid_type?(:runner, _value), do: false
  defp valid_type?(:release_env, mode), do: mode in @release_env_modes

  defp valid_type?(:idle_timeout_ms, :infinity), do: true

  defp valid_type?(key, value) when key in [:timeout, :idle_timeout_ms],
    do: is_integer(value) and value > 0

  defp valid_type?(:env, value) when is_list(value),
    do: not List.improper?(value) and Enum.all?(value, &env_entry?/1)

  defp valid_type?(:env, value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, &env_entry?/1)

  defp valid_type?(:env, _value), do: false
  # Checked by their own validators, or no-op keys that are already false.
  defp valid_type?(_key, _value), do: true

  # Names must be nonempty and cannot contain "=". NUL is invalid in either part.
  defp env_entry?({name, value}),
    do:
      name not in ["", []] and env_part?(name, [0, ?=]) and
        (value == false or env_part?(value, [0]))

  defp env_entry?(_entry), do: false

  defp env_part?(part, forbidden) when is_binary(part),
    do: String.valid?(part) and env_chars?(String.to_charlist(part), forbidden)

  defp env_part?(part, forbidden), do: env_chars?(part, forbidden)

  defp env_chars?([], _forbidden), do: true

  defp env_chars?([char | rest], forbidden)
       when is_integer(char) and (char in 0..0xD7FF or char in 0xE000..0x10FFFF),
       do: char not in forbidden and env_chars?(rest, forbidden)

  defp env_chars?(_part, _forbidden), do: false

  defp validate_approval_policy(value) when value in [nil | @approval_policies], do: :ok
  defp validate_approval_policy(value), do: {:error, {:invalid_approval_policy, value}}

  defp validate_sandbox(value) when value in [nil | @sandbox_modes], do: :ok

  defp validate_sandbox(value), do: {:error, {:invalid_option, :sandbox, value}}

  defp validate_working_dir(value) when is_binary(value) or is_nil(value), do: :ok
  defp validate_working_dir(value), do: {:error, {:invalid_option, :working_dir, value}}

  defp validate_response_text(value) when is_nil(value) or value in @response_text_modes,
    do: :ok

  defp validate_response_text(value), do: {:error, {:invalid_option, :response_text, value}}
end
