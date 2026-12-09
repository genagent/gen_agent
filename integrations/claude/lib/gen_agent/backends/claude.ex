defmodule GenAgent.Backends.Claude do
  @moduledoc """
  `GenAgent.Backend` implementation backed by `ClaudeWrapper`.

  Each session wraps a set of `ClaudeWrapper` options (config +
  query-level) and threads the Claude CLI's `session_id` across turns
  so that a persistent conversation is maintained without any
  `ClaudeWrapper.Session` or `ClaudeWrapper.SessionServer` involvement.

  ## Options

  `start_session/1` accepts `ClaudeWrapper.stream/2` options except
  `:no_session_persistence`, which cannot be enabled because this backend
  resumes the CLI session on later turns. Unknown keys return
  `{:error, {:unknown_option, key}}` and malformed values return
  `{:error, {:invalid_option, key, value}}`:

    * Config: `:binary` (a path or `:bundled`), `:working_dir` (deprecated
      alias `:cwd`), `:env` (a map or `{name, value}` list; `false` unsets),
      `:timeout`, `:verbose`, `:debug`
    * Query: every key `ClaudeWrapper.Query.apply_opts/2` handles, such as
      `:model`, `:system_prompt` (with deprecated `:system` and `:instructions`
      aliases), `:append_system_prompt`, `:settings`,
      `:max_turns`, `:max_budget_usd`, `:permission_mode`, `:effort`,
      `:json_schema`, `:allowed_tools`, `:files`, `:output_format`,
      `:include_partial_messages` (on by default)

  Plus a backend-only option:

    * `:stream_fn` -- a 2-arity function `(prompt, opts) -> Enumerable.t()`
      that replaces the default `&ClaudeWrapper.stream/2`. Intended for
      tests; production code should leave this alone.

  `options_schema/0` describes every accepted key for hosts, marking the
  session-managed ones `internal: true` and those that affect endpoints,
  credentials, executed code, files or permissions `sensitive: true`.
  `check_options/1` runs the same checks as `start_session/1` without
  starting a session. `:stream_fn`, when given, must be a 2-arity function.

  ## Session continuation

  Pass `resume: id` to `GenAgent.start_agent/2` to continue a stored Claude
  conversation on the first turn. This portable option requires the first
  `gen_agent` core release after 0.12.0.

  When the terminal `:result` event arrives, `update_session/2` captures `session_id`
  from the event data and stores it on the session struct. Under GenAgent,
  `prompt/3` also checkpoints a raw `system` or terminal ID as soon as it
  arrives, so failed and interrupted turns can resume. Subsequent
  turns pass that id through Claude's `--resume` flag, without forwarding
  the first turn's `:session_id`, `:continue_session`, or `:from_pr` options. A completed
  result also stores session usage totals for calculating the next turn's usage.

  `reset_session/1` (called by `GenAgent.reset_session/2` while the agent is
  idle) clears the captured id and usage baseline and drops `:session_id`, `:continue_session`,
  `:from_pr`, and `:resume` from the session options, so the next turn starts a new
  Claude conversation. Earlier conversations remain in Claude's own history.

  `terminate_session/1` has no native process to close. GenAgent cancels
  its prompt task on interrupt, watchdog, stop, or agent death, but the
  default Port runner closes pipes without guaranteeing that the CLI and
  its subprocesses have exited. Choose a runner with process-group
  termination when OS-level settlement is required.
  """

  @behaviour GenAgent.Backend

  require Logger

  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Claude.EventTranslator
  @compile {:no_warn_undefined, Error}

  defstruct [
    :opts,
    :stream_fn,
    session_id: nil,
    usage_baseline: nil
  ]

  @type t :: %__MODULE__{
          opts: keyword(),
          stream_fn: (String.t(), keyword() -> Enumerable.t()),
          session_id: String.t() | nil,
          usage_baseline: map() | nil
        }

  @impl GenAgent.Backend
  def start_session(opts) do
    with :ok <- check_options(opts) do
      {stream_fn, opts} = Keyword.pop(opts, :stream_fn, &ClaudeWrapper.stream/2)

      {:ok,
       %__MODULE__{
         opts: opts |> normalize_system_prompt() |> normalize_opts(),
         stream_fn: stream_fn
       }}
    end
  end

  # Older supported core versions do not declare this optional callback.
  if {:check_options, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def check_options(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, {:invalid_options, opts}}

      Keyword.get(opts, :no_session_persistence) ->
        {:error, {:unsupported_option, :no_session_persistence}}

      true ->
        with :ok <- validate_opts(opts), do: check_system_prompt(opts)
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

  defp do_prompt(session, prompt, checkpoint) do
    call_opts = merge_resume(session.opts, session.session_id)

    resumed? = Enum.any?([:resume, :continue_session, :from_pr], &Keyword.get(call_opts, &1))
    baseline = if resumed?, do: session.usage_baseline, else: :fresh

    stream =
      session.stream_fn.(prompt, call_opts)
      |> Stream.each(&checkpoint_raw(&1, checkpoint))
      |> EventTranslator.translate_stream(usage_baseline: baseline)

    {:ok, stream, session}
  rescue
    e ->
      reason = {:stream_fn_raised, Exception.message(e)}

      if Code.ensure_loaded?(Error),
        do: {:error, Error.normalize(:claude, reason)},
        else: {:error, reason}
  end

  @impl GenAgent.Backend
  def update_session(%__MODULE__{} = session, %{session_id: sid, raw: %{} = raw})
      when is_binary(sid) do
    %{session | session_id: sid, usage_baseline: EventTranslator.usage_total(raw)}
  end

  def update_session(%__MODULE__{} = session, %{session_id: sid}) when is_binary(sid),
    do: checkpoint_session(session, sid)

  def update_session(%__MODULE__{} = session, _data), do: session

  if {:checkpoint_session, 2} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def checkpoint_session(%__MODULE__{session_id: sid} = session, sid), do: session

  def checkpoint_session(%__MODULE__{} = session, sid),
    do: %{session | session_id: sid, usage_baseline: nil}

  if {:reset_session, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def reset_session(%__MODULE__{} = session) do
    opts = Keyword.drop(session.opts, [:session_id, :continue_session, :from_pr, :resume])
    {:ok, %{session | session_id: nil, usage_baseline: nil, opts: opts}}
  end

  @impl GenAgent.Backend
  def resume_session(session_id, opts) when is_binary(session_id) do
    with {:ok, session} <- start_session(opts) do
      {:ok, %{session | session_id: session_id}}
    end
  end

  @impl GenAgent.Backend
  def terminate_session(%__MODULE__{}), do: :ok

  # ---------------------------------------------------------------------------
  # Options schema
  # ---------------------------------------------------------------------------

  @permission_modes [:default, :accept_edits, :bypass_permissions, :plan, :dont_ask, :auto]
  @efforts [:low, :medium, :high, :xhigh, :max]
  @input_formats [:text, :stream_json]
  @output_formats [:text, :json, :stream_json]
  @hermetic_modes [:full, :project]

  # Set by the backend or the host, never by users.
  @internal_opts [:stream_fn, :resume, :session_id, :continue_session, :no_session_persistence]

  # Affect endpoints, credentials, code that runs, files accessed or permissions.
  @sensitive_opts [
    :binary,
    :working_dir,
    :cwd,
    :env,
    :debug_file,
    :system_prompt_file,
    :append_system_prompt_file,
    :permission_mode,
    :permission_prompt_tool,
    :dangerously_skip_permissions,
    :tools,
    :allowed_tools,
    :disallowed_tools,
    :add_dir,
    :mcp_config,
    :strict_mcp_config,
    :betas,
    :files,
    :plugin_dirs,
    :plugin_urls,
    :agent,
    :agents_json,
    :setting_sources,
    :settings,
    :bare,
    :safe_mode,
    :hermetic,
    :from_pr,
    :worktree
  ]

  @option_docs [
    binary: "Path to the Claude CLI, or :bundled.",
    working_dir: "Directory the CLI runs in.",
    cwd: "Deprecated alias for working_dir.",
    env: "Environment variables as a map or {name, value} list; false unsets one.",
    timeout: "CLI timeout in milliseconds (positive).",
    verbose: "Enable verbose CLI output.",
    debug: "Enable CLI debug output.",
    debug_filter: "Categories to include in debug output.",
    debug_file: "File that receives debug output.",
    model: "Model name or alias.",
    fallback_model: "Model to use when the primary model is unavailable.",
    system_prompt: "System prompt that replaces the default.",
    system: "Deprecated alias for system_prompt.",
    instructions: "Deprecated alias for system_prompt.",
    system_prompt_file: "File containing the system prompt.",
    append_system_prompt: "Text appended to the system prompt.",
    append_system_prompt_file: "File whose contents are appended to the system prompt.",
    exclude_dynamic_system_prompt_sections: "Move per-machine sections out of the system prompt.",
    permission_mode: "How tool permissions are handled.",
    permission_prompt_tool: "MCP tool that answers permission prompts.",
    dangerously_skip_permissions: "Skip all permission checks.",
    effort: "Reasoning effort.",
    max_thinking_tokens: "Thinking token budget (positive).",
    max_turns: "Maximum agentic turns per prompt (positive).",
    max_budget_usd: "Maximum spend in US dollars (positive).",
    json_schema: "JSON Schema text that constrains the output.",
    tools: "Built-in tools to make available.",
    allowed_tools: "Tool patterns allowed without prompting.",
    disallowed_tools: "Tool patterns that are denied.",
    add_dir: "Additional directories tools may access.",
    mcp_config: "MCP server configuration files or JSON.",
    strict_mcp_config: "Use only the MCP servers from mcp_config.",
    betas: "Beta headers to send.",
    files: "File resources to download at startup.",
    plugin_dirs: "Directories to load plugins from.",
    plugin_urls: "URLs to load plugins from.",
    agent: "Agent to use for the session.",
    agents_json: "JSON definitions of custom agents.",
    setting_sources: "Comma-separated setting sources to load.",
    settings: "Settings file path or JSON.",
    output_format: "CLI output format.",
    input_format: "CLI input format.",
    include_partial_messages: "Stream partial messages. On by default.",
    include_hook_events: "Include hook events in the output.",
    replay_user_messages: "Echo user messages back on the output stream.",
    prompt_suggestions: "Emit prompt suggestions.",
    brief: "Enable the CLI's brief mode.",
    bare: "Run in minimal mode without automatic discovery.",
    safe_mode: "Run with customizations disabled.",
    hermetic: "Isolate the run from user configuration (true, :full or :project).",
    disable_slash_commands: "Disable slash commands.",
    name: "Display name for the session.",
    from_pr: "Resume the session linked to a pull request.",
    fork_session: "Create a new session id when resuming.",
    worktree: "Run in a new git worktree (true or a worktree name).",
    tmux: "Create a tmux session for the worktree.",
    resume: "Session id to resume; managed by the backend after the first turn.",
    session_id: "Session id for a new conversation.",
    continue_session: "Continue the most recent conversation in the directory.",
    no_session_persistence: "Cannot be enabled: the backend resumes sessions.",
    stream_fn: "2-arity function replacing ClaudeWrapper.stream/2, for tests."
  ]

  # Older supported core versions do not declare this optional callback.
  if {:options_schema, 0} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def options_schema do
    Enum.map(@option_docs, fn {name, doc} ->
      {type, values} = option_type(name)

      {name,
       %{
         type: type,
         values: values,
         doc: doc,
         internal: name in @internal_opts,
         nullable: name != :stream_fn,
         sensitive: name in @sensitive_opts
       }}
    end)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  @binary_opts [
    :working_dir,
    :cwd,
    :model,
    :fallback_model,
    :system_prompt,
    :system,
    :instructions,
    :system_prompt_file,
    :append_system_prompt,
    :append_system_prompt_file,
    :permission_prompt_tool,
    :json_schema,
    :agent,
    :agents_json,
    :setting_sources,
    :settings,
    :resume,
    :session_id,
    :from_pr,
    :debug_filter,
    :debug_file,
    :name
  ]
  @boolean_opts [
    :debug,
    :verbose,
    :brief,
    :strict_mcp_config,
    :dangerously_skip_permissions,
    :include_partial_messages,
    :continue_session,
    :no_session_persistence,
    :fork_session,
    :tmux,
    :prompt_suggestions,
    :replay_user_messages,
    :bare,
    :disable_slash_commands,
    :include_hook_events,
    :safe_mode,
    :exclude_dynamic_system_prompt_sections
  ]
  @list_opts [:tools, :allowed_tools, :disallowed_tools, :files, :plugin_dirs, :plugin_urls]
  @binary_or_list_opts [:add_dir, :mcp_config, :betas]
  @known_opts @binary_opts ++
                @boolean_opts ++
                @list_opts ++
                @binary_or_list_opts ++
                [
                  :binary,
                  :env,
                  :timeout,
                  :output_format,
                  :input_format,
                  :max_turns,
                  :max_budget_usd,
                  :max_thinking_tokens,
                  :permission_mode,
                  :effort,
                  :hermetic,
                  :worktree
                ]

  # Every key start_session/1 accepts; options_schema/0 must describe each.
  @accepted_opts [:stream_fn | @known_opts]

  @doc false
  def __option_keys__, do: @accepted_opts

  defp option_type(:binary), do: {[:string, :atom], [:bundled]}
  defp option_type(:worktree), do: {[:boolean, :string], nil}
  defp option_type(:hermetic), do: {[:boolean, :atom], @hermetic_modes}
  defp option_type(:permission_mode), do: {:atom, @permission_modes}
  defp option_type(:effort), do: {:atom, @efforts}
  defp option_type(:input_format), do: {:atom, @input_formats}
  defp option_type(:output_format), do: {:atom, @output_formats}
  defp option_type(:env), do: {[:string_pairs, :map], nil}
  defp option_type(:max_budget_usd), do: {:number, nil}
  defp option_type(:stream_fn), do: {:any, nil}

  defp option_type(key) when key in [:timeout, :max_turns, :max_thinking_tokens],
    do: {:integer, nil}

  defp option_type(key) when key in @binary_opts, do: {:string, nil}
  defp option_type(key) when key in @boolean_opts, do: {:boolean, nil}
  defp option_type(key) when key in @list_opts, do: {:list, nil}
  defp option_type(key) when key in @binary_or_list_opts, do: {[:string, :list], nil}

  defp validate_opts(opts) do
    Enum.find_value(opts, :ok, fn {key, value} ->
      case validate_opt(key, value) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp validate_opt(key, _value) when key not in @accepted_opts,
    do: {:error, {:unknown_option, key}}

  defp validate_opt(:stream_fn, v), do: check(:stream_fn, v, is_function(v, 2))
  defp validate_opt(_key, nil), do: :ok

  defp validate_opt(:binary, v), do: check(:binary, v, v == :bundled or is_binary(v))
  defp validate_opt(:worktree, v), do: check(:worktree, v, is_boolean(v) or is_binary(v))

  defp validate_opt(:max_thinking_tokens, v),
    do: check(:max_thinking_tokens, v, is_integer(v) and v > 0)

  defp validate_opt(:input_format, v), do: check(:input_format, v, v in @input_formats)
  defp validate_opt(:permission_mode, v), do: check(:permission_mode, v, v in @permission_modes)
  defp validate_opt(:effort, v), do: check(:effort, v, v in @efforts)

  defp validate_opt(:hermetic, v),
    do: check(:hermetic, v, is_boolean(v) or v in @hermetic_modes)

  defp validate_opt(:max_turns, v), do: check(:max_turns, v, is_integer(v) and v > 0)
  defp validate_opt(:max_budget_usd, v), do: check(:max_budget_usd, v, is_number(v) and v > 0)
  defp validate_opt(:timeout, v), do: check(:timeout, v, is_integer(v) and v > 0)
  defp validate_opt(:env, v), do: check(:env, v, valid_env?(v))

  defp validate_opt(:output_format, v),
    do: check(:output_format, v, v in @output_formats)

  defp validate_opt(key, v) when key in @binary_opts, do: check(key, v, is_binary(v))
  defp validate_opt(key, v) when key in @boolean_opts, do: check(key, v, is_boolean(v))

  defp validate_opt(key, v) when key in [:allowed_tools, :disallowed_tools],
    do: check(key, v, tool_pattern_list?(v))

  defp validate_opt(key, v) when key in @list_opts, do: check(key, v, binary_list?(v))

  defp validate_opt(key, v) when key in @binary_or_list_opts,
    do: check(key, v, is_binary(v) or binary_list?(v))

  # Environment entries as the wrapper runner consumes them: a map or a list of
  # `{name, value}` tuples, names as strings or atoms, values as strings, or
  # `false` to unset the variable.
  defp valid_env?(env) when is_map(env) and not is_struct(env) do
    valid_env_entries?(env)
  end

  defp valid_env?(env) when is_list(env) do
    valid_env_entries?(env)
  end

  defp valid_env?(_env), do: false

  defp valid_env_entries?(env) do
    Enum.all?(env, fn
      {key, value} -> (is_binary(key) or is_atom(key)) and (is_binary(value) or value == false)
      _ -> false
    end)
  end

  defp binary_list?(v), do: is_list(v) and Enum.all?(v, &is_binary/1)

  defp tool_pattern_list?(v) do
    is_list(v) and
      Enum.all?(v, fn
        value when is_binary(value) -> true
        %ClaudeWrapper.ToolPattern{value: value} when is_binary(value) -> true
        _ -> false
      end)
  end

  defp check(_key, _value, true), do: :ok
  defp check(key, value, false), do: {:error, {:invalid_option, key, value}}

  @system_prompt_keys [:system_prompt, :system, :instructions]

  defp check_system_prompt(opts) do
    present = Enum.filter(@system_prompt_keys, &Keyword.has_key?(opts, &1))

    case Enum.uniq(Enum.map(present, &Keyword.fetch!(opts, &1))) do
      [_first, _second | _] -> {:error, {:conflicting_options, present}}
      _ -> :ok
    end
  end

  # Assumes check_system_prompt/1 passed, so every present value is the same.
  defp normalize_system_prompt(opts) do
    case Enum.filter(@system_prompt_keys, &Keyword.has_key?(opts, &1)) do
      [] ->
        opts

      [first | _] = present ->
        Enum.each(present -- [:system_prompt], fn alias_key ->
          Logger.warning("#{inspect(alias_key)} is deprecated; use :system_prompt")
        end)

        value = Keyword.fetch!(opts, first)

        opts
        |> Keyword.drop([:system, :instructions])
        |> Keyword.put(:system_prompt, value)
    end
  end

  defp normalize_opts(opts) do
    opts = Keyword.put_new(opts, :include_partial_messages, true)

    case Keyword.pop(opts, :cwd) do
      {nil, rest} ->
        rest

      {cwd, rest} ->
        Logger.warning(":cwd is deprecated; use :working_dir")
        Keyword.put_new(rest, :working_dir, cwd)
    end
  end

  defp merge_resume(opts, nil), do: opts

  defp merge_resume(opts, session_id) do
    opts
    |> Keyword.drop([:session_id, :continue_session, :from_pr])
    |> Keyword.put(:resume, session_id)
  end

  defp checkpoint_raw(_event, nil), do: :ok

  defp checkpoint_raw(%{type: type, data: %{"session_id" => id}}, checkpoint)
       when type in ["system", "result", "error"] do
    checkpoint_present_id(id, checkpoint)
  end

  defp checkpoint_raw(_event, _checkpoint), do: :ok

  defp checkpoint_present_id(nil, _checkpoint), do: :ok

  defp checkpoint_present_id(id, checkpoint) do
    case checkpoint.(id) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "Claude session checkpoint rejected: #{reason}"
    end
  end
end
