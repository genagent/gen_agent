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
  `{:error, {:invalid_option, key, value}}` (`:invalid` in place of a secret value).
  Malformed option lists also replace secret values with `:invalid`.

    * Config: `:binary` (a path or `:bundled`), `:working_dir` (deprecated
      alias `:cwd`), `:env` (a map or `{name, value}` list; `false` unsets),
      `:timeout`, `:idle_timeout_ms`, `:max_line_bytes` (default 64 MiB),
      `:release_env` (`:scrub`, the default, removes mix release boot
      variables from the CLI's environment; `:inherit` keeps them),
      `:runner`, `:runner_options`, `:verbose`, `:debug`
    * Query: every key `ClaudeWrapper.Query.apply_opts/2` handles, such as
      `:model`, `:system_prompt` (with deprecated `:system` and `:instructions`
      aliases), `:append_system_prompt`, `:settings`,
      `:max_turns`, `:max_budget_usd`, `:permission_mode`, `:effort`,
      `:json_schema`, `:allowed_tools`, `:files`, `:extra_args`,
      `:include_partial_messages` (on by default). `:output_format` is
      deprecated: streaming always uses stream-json.

  A `nil` value is the same as leaving the option out, except for
  `:stream_fn`, which rejects it. Session selectors the CLI cannot combine
  are rejected: `:resume` with `:continue_session`, `:session_id` with
  either unless `:fork_session` is set, and `:fork_session` without
  `:resume` or `:continue_session`. Giving one of these four keys twice
  returns `{:error, {:duplicate_option, key}}`.

  Plus backend-only options:

    * `:mode` -- `:per_turn` (the default) runs one CLI process per turn;
      `:duplex` keeps one process open across turns. See "Duplex mode".
    * `:stream_fn` -- a 2-arity function `(prompt, opts) -> Enumerable.t()`
      that replaces the default `&ClaudeWrapper.stream/2`. Intended for
      tests; production code should leave this alone.
    * `:permission_requests` -- in `:duplex` mode, `:deny` (the default)
      denies every tool permission request; `:ask` holds it for the host to
      answer. See "Permission requests".
    * `:permission_request_timeout_ms` -- with `:ask`, how long a request
      waits for an answer before it is denied (positive; default 120000).
    * `:duplex_start_fn` -- in `:duplex` mode, a 1-arity function that
      replaces `ClaudeWrapper.DuplexSession.start_link/1`. It receives the
      keyword list that function would get and returns `{:ok, pid}` or
      `{:error, reason}`. Intended for tests.

  `options_schema/0` describes every accepted key for hosts, marking the
  session-managed ones `internal: true` and those that affect endpoints,
  credentials, executed code, files or permissions `sensitive: true`.
  Options that can carry credentials are marked `secret: true`.
  `check_options/1` runs the same checks as `start_session/1` without
  starting a session. `:stream_fn`, when given, must be a 2-arity function,
  and `:duplex_start_fn` a 1-arity function.

  ## Session continuation

  Pass `resume: id` to `GenAgent.start_agent/2` to continue a stored Claude
  conversation on the first turn. This portable option requires
  `gen_agent` core 0.13.0 or later.

  When the terminal `:result` event arrives, `update_session/2` captures `session_id`
  from the event data and stores it on the session struct. Under GenAgent,
  `prompt/3` also checkpoints a raw `system` or terminal ID as soon as it
  arrives, so failed and interrupted turns can resume. Subsequent
  turns pass that id through Claude's `--resume` flag, without forwarding
  the first turn's `:session_id`, `:continue_session`, or `:from_pr` options. A completed
  result also stores session usage totals for calculating the next turn's usage.
  In `:duplex` mode the id is passed with `--resume` only when a new CLI
  process starts; turns in a running process continue its conversation.

  `reset_session/1` (called by `GenAgent.reset_session/2` while the agent is
  idle) clears the captured id and usage baseline and drops `:session_id`,
  `:continue_session`, `:from_pr`, `:resume` and `:fork_session` from the
  session options, so the next turn starts a new Claude conversation.
  Earlier conversations remain in Claude's own history. In `:duplex` mode it
  also closes the running CLI process.

  In `:per_turn` mode `terminate_session/1` has no native process to close.
  GenAgent cancels its prompt task on interrupt, watchdog, stop, or agent
  death, and the default Port runner then signals the CLI process only,
  without waiting for it or its subprocesses to exit. Choose a runner with
  process-group termination when OS-level settlement is required.

  ## Duplex mode

  With `mode: :duplex`, one `ClaudeWrapper.DuplexSession` (a CLI process
  speaking stream-json on stdin and stdout) serves every turn, instead of a
  new CLI process per turn. `start_session/1` starts a small holder process,
  unlinked, that monitors the agent. The holder starts the CLI process lazily
  on the first turn, and again on the turn after it dies, then resuming the
  stored session id with `--resume`. The holder also records the latest
  session id the CLI reports, and resumes that one when the session has none
  (a first turn interrupted before its id was checkpointed). It closes the
  process on `reset_session/1` (which also clears the recorded id),
  `terminate_session/1` or the agent's death, killing it if it does not
  close in time. With the default Port adapter that wait covers the session
  process only: the OS CLI process can outlive it briefly while the wrapper
  signals it, which is harmless after a reset since the next turn starts a
  new conversation; the Forcola adapter terminates the CLI's process group.

    * Turns: each turn sends the prompt to the running process and translates
      its events exactly as in `:per_turn` mode. The model and tools are not
      reported on `:session`: the duplex init event carries only the id.
    * Interrupt: when GenAgent cancels the prompt task (interrupt, watchdog or
      stop), the CLI receives the protocol `interrupt`. The process accepts
      the next prompt once the interrupted turn's result arrives; the next
      turn waits up to 10 seconds for that. If it does not arrive within 10
      seconds of a turn first finding the process busy, the process is
      closed (by that turn, failing with a `:turn_in_flight` error, or by a
      later turn when a shorter watchdog cancelled the earlier ones), and a
      new process resumes the conversation.
    * Process exit: a CLI process that exits mid-turn fails the turn with a
      `:duplex_closed` error. The session id is kept, so the next turn
      resumes it in a new process.
    * Options: settings are fixed per process. `:timeout` is the deadline of
      each turn (none when unset), after which the turn fails and is
      interrupted. `:max_line_bytes` bounds each output line, as in
      `:per_turn` mode. `:runner_options` (non-empty), `:idle_timeout_ms`
      and `:stream_fn` are rejected with
      `{:error, {:conflicting_options, [:mode, key]}}`, and `:duplex_start_fn`
      is rejected outside `:duplex` mode.
    * Runner: `runner: ClaudeWrapper.Runner.Forcola` selects the wrapper's
      Forcola duplex adapter (`ClaudeWrapper.DuplexSession.Adapter.Forcola`,
      which needs the `forcola` dependency). No runner, or
      `ClaudeWrapper.Runner.Port`, uses the wrapper's default duplex adapter
      (`config :claude_wrapper, :duplex_adapter`, else its Port adapter). Any
      other runner is rejected with
      `{:error, {:conflicting_options, [:mode, :runner]}}`.
    * Delivered input: `GenAgent.deliver/3` works only in this mode. See
      "Delivering input".
    * Permissions: tool permission requests are denied, so give the agent a
      `:permission_mode` or `:allowed_tools` for the tools it needs, as in
      `:per_turn` mode, or answer them with `permission_requests: :ask`.

    * Turn attribution: a turn reads only the frames `ClaudeWrapper.DuplexSession`
      tags with that turn (`subscribe(pid, tag_turns: true)`), so frames of
      an earlier, interrupted turn and frames outside any turn are ignored,
      however late the prompt task reads them.

  Known limitation: the wrapper attributes frames as documented under
  "Turn-tagged subscriptions" in `ClaudeWrapper.DuplexSession`. An
  interrupted turn keeps its tag until its result, but the CLI does not
  identify every frame: one without a message id that the session processes
  after the next turn has become active is tagged with that turn, and is
  then part of it.

  ## Delivering input

  `deliver/3` (reached through `GenAgent.deliver/3`) supplies text to the
  running CLI process without starting a turn, using
  `ClaudeWrapper.DuplexSession.inject/3`. It needs `mode: :duplex`; in
  `:per_turn` mode it returns `{:error, :unsupported}`. Observed with
  Claude Code 2.1.346:

    * During a turn the text joins it, if the turn reads it. A turn that
      makes no further tool call does not see the text, which then becomes
      context for the next turn. The receipt therefore has no
      `:joined_running_turn`: whether the running turn saw the text is not
      known.
    * Joined text works as information, not as an instruction. To change
      what the agent does, queue a prompt with `GenAgent.tell/3`, or
      interrupt and prompt again.
    * When idle the text is context for the next turn only. The CLI
      acknowledges it with a zero-turn result that is not reported as a turn.
    * The CLI has no field for where input came from, so the source is in
      the text. With `from: name` the CLI receives
      `Message from agent "name" (not from the user): text`; without it,
      `Note (not from the user): text`. Backslashes in the text are doubled,
      line breaks (CR, LF, CRLF, VT, FF, NEL, LS, PS) become a literal `\\n`,
      and every other control or format character (such as the record
      separator U+001E or the bidi override U+202E) becomes a visible
      `\\u{XXXX}`, so one delivery is one line and cannot imitate another
      message.

  The receipt is `%{mode: mode, accepted: true, bytes: bytes}`: the session
  wrote the line (`bytes` long) to the CLI. Errors:

    * `{:error, :unsupported}` -- not a duplex session.
    * `{:error, :no_active_session}` -- no live CLI process (none has been
      started yet, or it exited). Delivery never starts one.
    * `{:error, {:unsupported, {:cli_version, version, minimum}}}` -- the
      CLI reported a version older than the lowest verified for this input
      (2.1.346). Unknown versions are allowed.
    * `{:error, {:text_too_large, bytes, 8192}}` -- text over 8 KiB, before
      escaping. `{:error, :invalid_text}` for empty text or text that is not
      valid UTF-8, and
      `{:error, :invalid_mode}` for a mode other than `:join` or `:context`.
    * `{:error, {:invalid_from, reason}}` -- a label that is not a string
      (`:not_a_string`), empty (`:empty`), over 64 bytes (`:too_long`), or
      has invalid UTF-8, control or format characters, line separators or
      quotes (`:invalid_characters`).
    * `{:error, :timeout}` -- the holder or the session did not answer
      within 1.5 s, inside core's 2 s limit. The outcome is unknown: the
      session can still write a line it has received.
    * `{:error, {:inject_failed, kind}}` -- another wrapper error.

  Delivery never waits for the running turn. The acknowledgement and any
  replay of the input do not change the turn's events, the recorded session
  id, or how an unsettled interrupt is detected.

  ## Permission requests

  With `mode: :duplex, permission_requests: :ask`, a tool permission request
  from the CLI is held instead of denied. `GenAgent.pending_requests/2` lists
  the held requests, oldest first, as `GenAgent.Request` structs
  (`kind: :tool_permission`, with the tool name and input), and
  `GenAgent.respond/4` answers one:

    * `:allow` -- runs the tool with the requested input.
    * `{:allow, input}` -- runs it with `input` instead.
    * `{:deny, reason}` -- blocks it; the model sees `reason` (at most 1 KiB).

  Only requests the CLI sends are held: a tool already allowed or denied by
  `:permission_mode`, `:allowed_tools` or settings does not ask.

  An unanswered request holds the turn until it is answered or
  `:permission_request_timeout_ms` passes, when it is denied. The turn
  watchdog and `:timeout` keep running meanwhile, so set them longer than the
  time you allow for an answer. At most 16 requests are held; further ones
  are denied at once.

  Held requests are dropped when the turn ends or is interrupted, the session
  is reset, or the CLI process exits; those of an interrupted or timed-out
  turn are also denied. A request is answered at most once. Errors:

    * `{:error, :unknown_request}` -- not pending: answered, expired, dropped
      or never issued.
    * `{:error, :unsupported}` -- not a duplex session with `:ask`.
    * `{:error, :no_active_session}` -- no live CLI process.
    * `{:error, :invalid_decision}` -- not one of the decisions above, a
      reason over 1 KiB or not valid UTF-8, or an input that cannot be encoded
      as JSON. The request stays pending.
    * `{:error, :timeout}` -- the holder or the session did not answer within
      1.5 s. The outcome is unknown.

  Tool input can hold sensitive content. The backend does not log it or deny
  reasons.
  """

  @behaviour GenAgent.Backend

  require Logger

  alias ClaudeWrapper.{DuplexSession, Result, StreamEvent}
  alias GenAgent.Backend.Error
  alias GenAgent.Backends.Claude.{Duplex, EventTranslator}
  @compile {:no_warn_undefined, Error}
  # Older supported core versions have no pending requests.
  @compile {:no_warn_undefined, GenAgent.Request}

  @default_request_timeout_ms 120_000

  defstruct [
    :opts,
    :stream_fn,
    session_id: nil,
    usage_baseline: nil,
    mode: :per_turn,
    duplex: nil,
    permission_requests: :deny
  ]

  @type t :: %__MODULE__{
          opts: keyword(),
          stream_fn: (String.t(), keyword() -> Enumerable.t()),
          session_id: String.t() | nil,
          usage_baseline: map() | nil,
          mode: :per_turn | :duplex,
          duplex: pid() | nil,
          permission_requests: :deny | :ask
        }

  @impl GenAgent.Backend
  def start_session(opts) do
    with :ok <- check_options(opts) do
      {stream_fn, opts} = Keyword.pop(opts, :stream_fn, &ClaudeWrapper.stream/2)
      {mode, opts} = Keyword.pop(opts, :mode)
      {start_fn, opts} = Keyword.pop(opts, :duplex_start_fn, &DuplexSession.start_link/1)

      {requests, opts} = Keyword.pop(opts, :permission_requests)
      {request_timeout, opts} = Keyword.pop(opts, :permission_request_timeout_ms)

      session = %__MODULE__{
        opts: opts |> drop_nils() |> normalize_system_prompt() |> normalize_opts(),
        stream_fn: stream_fn,
        permission_requests: requests || :deny
      }

      if mode == :duplex,
        do: start_duplex(session, start_fn, request_timeout || @default_request_timeout_ms),
        else: {:ok, session}
    end
  end

  # The holder is started in the calling (agent) process and monitors it.
  defp start_duplex(session, start_fn, request_timeout) do
    with {:ok, holder} <- Duplex.start(self(), start_fn, request_timeout) do
      {:ok, %{session | mode: :duplex, duplex: holder}}
    end
  end

  # Older supported core versions do not declare this optional callback.
  if {:check_options, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def check_options(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, {:invalid_options, redact_secret_entries(opts)}}

      Keyword.get(opts, :no_session_persistence) ->
        {:error, {:unsupported_option, :no_session_persistence}}

      true ->
        with :ok <- validate_opts(opts),
             set = drop_nils(opts),
             :ok <- check_system_prompt(set),
             :ok <- check_session_selectors(set),
             do: check_mode(set)
    end
  end

  # Options the duplex transport cannot honor, and the duplex test seam
  # outside duplex mode.
  # The runners a duplex transport exists for: Forcola selects the wrapper's
  # Forcola duplex adapter, Port (or no runner) its default adapter.
  @duplex_adapters %{ClaudeWrapper.Runner.Forcola => ClaudeWrapper.DuplexSession.Adapter.Forcola}
  @duplex_runners [ClaudeWrapper.Runner.Port, ClaudeWrapper.Runner.Forcola]

  defp check_mode(opts) do
    conflict =
      if opts[:mode] == :duplex do
        Enum.find([:runner_options, :idle_timeout_ms, :stream_fn], fn key ->
          Keyword.has_key?(opts, key) and opts[key] != []
        end) || if(opts[:runner] not in [nil | @duplex_runners], do: :runner)
      else
        cond do
          Keyword.has_key?(opts, :duplex_start_fn) -> :duplex_start_fn
          opts[:permission_requests] == :ask -> :permission_requests
          true -> nil
        end
      end

    if conflict, do: {:error, {:conflicting_options, [:mode, conflict]}}, else: :ok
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

  # Options that chose the conversation; spent once an id is captured.
  @spent_selectors [:fork_session, :session_id, :continue_session]

  defp do_prompt(%__MODULE__{mode: :duplex} = session, prompt, checkpoint) do
    # Built from the session as it is now (after any reset or checkpoint), and
    # used only if the holder has no live process.
    opts = session.opts

    permission =
      if session.permission_requests == :ask,
        do: [on_permission: Duplex.permission_handler(session.duplex)],
        else: []

    build = fn resume_id, recorded? ->
      # A recorded id is a conversation already chosen (forked) by an earlier
      # process, so the first turn's selectors are spent.
      opts = if recorded?, do: Keyword.drop(opts, @spent_selectors), else: opts
      duplex_start_opts(opts, resume_id) ++ permission
    end

    case Duplex.checkout(session.duplex, session.session_id, build) do
      {:ok, pid, started} ->
        # A new process was started resuming `resume_id` (which may be one the
        # holder recorded); a running one continues its own conversation.
        {resume_id, translate_resume_id} =
          case started do
            {:started, id} -> {id, merge_resume(opts, id)[:resume]}
            :reused -> {session.session_id, nil}
          end

        call_opts = merge_resume(opts, resume_id)
        resumed? = Enum.any?([:resume, :continue_session, :from_pr], &Keyword.get(call_opts, &1))
        baseline = if resumed?, do: session.usage_baseline, else: :fresh

        stream =
          session.duplex
          |> duplex_stream(pid, prompt, turn_timeout(opts))
          |> Stream.each(&checkpoint_raw(&1, checkpoint))
          |> EventTranslator.translate_stream(
            usage_baseline: baseline,
            resume_id: translate_resume_id
          )

        {:ok, stream, session}

      {:error, reason} ->
        {:error, backend_error({:duplex_start_failed, start_failure_message(reason)})}
    end
  end

  defp do_prompt(session, prompt, checkpoint) do
    call_opts =
      session.opts
      |> merge_resume(session.session_id)
      |> bound_runner_lines()

    resumed? = Enum.any?([:resume, :continue_session, :from_pr], &Keyword.get(call_opts, &1))
    baseline = if resumed?, do: session.usage_baseline, else: :fresh

    stream =
      session.stream_fn.(prompt, call_opts)
      |> Stream.each(&checkpoint_raw(&1, checkpoint))
      |> EventTranslator.translate_stream(usage_baseline: baseline, resume_id: call_opts[:resume])
      |> hold_result(runner_options(call_opts) not in [nil, []])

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
    %{
      capture_id(session, sid)
      | session_id: sid,
        usage_baseline: EventTranslator.usage_total(raw)
    }
  end

  def update_session(%__MODULE__{} = session, %{session_id: sid}) when is_binary(sid),
    do: checkpoint_session(session, sid)

  def update_session(%__MODULE__{} = session, _data), do: session

  if {:checkpoint_session, 2} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def checkpoint_session(%__MODULE__{session_id: sid} = session, sid), do: session

  def checkpoint_session(%__MODULE__{} = session, sid),
    do: %{capture_id(session, sid) | session_id: sid, usage_baseline: nil}

  # A new id means the selectors that chose the conversation have done their
  # work: a fork has happened, and :session_id or :continue_session would pick
  # the conversation again. Later turns resume the captured id instead, so
  # neither a per-turn call nor a duplex restart forks again. (@spent_selectors
  # is defined above do_prompt/3, which also uses it.)
  defp capture_id(%__MODULE__{session_id: sid} = session, sid), do: session

  defp capture_id(%__MODULE__{} = session, _sid),
    do: %{session | opts: Keyword.drop(session.opts, @spent_selectors)}

  if {:reset_session, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  def reset_session(%__MODULE__{} = session) do
    if session.mode == :duplex, do: Duplex.reset(session.duplex)

    opts =
      Keyword.drop(session.opts, [
        :session_id,
        :continue_session,
        :from_pr,
        :resume,
        :fork_session
      ])

    {:ok, %{session | session_id: nil, usage_baseline: nil, opts: opts}}
  end

  @impl GenAgent.Backend
  def resume_session(session_id, opts) when is_binary(session_id) do
    # Check the selectors as the turns will send them, with `session_id` resumed.
    resumed = if Keyword.keyword?(opts), do: merge_resume(opts, session_id), else: opts

    with {:ok, session} <- start_session(resumed) do
      {:ok, %{session | session_id: session_id, opts: Keyword.delete(session.opts, :resume)}}
    end
  end

  @impl GenAgent.Backend
  def terminate_session(%__MODULE__{mode: :duplex, duplex: holder}), do: Duplex.stop(holder)
  def terminate_session(%__MODULE__{}), do: :ok

  # ---------------------------------------------------------------------------
  # Delivering input
  # ---------------------------------------------------------------------------

  # Core kills the delivery worker after 2 s; answer well before that.
  @deliver_timeout_ms 1_500
  # The holder can be busy closing or starting a process; do not wait it out.
  @holder_timeout_ms 500
  @max_deliver_bytes 8 * 1024
  @max_from_bytes 64

  # Older supported core versions do not declare this optional callback.
  if {:deliver, 3} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  @doc """
  Deliver `text` to the running Claude CLI process without starting a turn.

  See "Delivering input" in the module documentation. Returns
  `{:ok, %{mode: mode, accepted: true, bytes: bytes}}`, where `bytes` is the
  size of the line written, or `{:error, reason}`.
  """
  @spec deliver(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def deliver(%__MODULE__{} = session, text, opts) when is_binary(text) and is_list(opts) do
    mode = Keyword.get(opts, :mode, :join)

    with :ok <- check_deliver_session(session),
         :ok <- check_deliver_mode(mode),
         {:ok, line} <- frame_delivery(text, Keyword.get(opts, :from)) do
      deadline = System.monotonic_time(:millisecond) + @deliver_timeout_ms

      with {:ok, pid} <- Duplex.current(session.duplex, @holder_timeout_ms),
           :ok <- inject(pid, line, remaining(deadline)) do
        {:ok, %{mode: mode, accepted: true, bytes: byte_size(line)}}
      end
    end
  end

  defp check_deliver_session(%__MODULE__{mode: :duplex}), do: :ok
  defp check_deliver_session(%__MODULE__{}), do: {:error, :unsupported}

  defp check_deliver_mode(mode) when mode in [:join, :context], do: :ok
  defp check_deliver_mode(_mode), do: {:error, :invalid_mode}

  # One delivery is one line, labelled as not coming from the user, so it can
  # neither pass as the user's words nor imitate a second message.
  defp frame_delivery("", _from), do: {:error, :invalid_text}

  defp frame_delivery(text, _from) when byte_size(text) > @max_deliver_bytes do
    {:error, {:text_too_large, byte_size(text), @max_deliver_bytes}}
  end

  # The wrapper JSON-encodes the line and crashes the session on invalid UTF-8.
  defp frame_delivery(text, from) do
    if String.valid?(text), do: frame_valid(text, from), else: {:error, :invalid_text}
  end

  defp frame_valid(text, nil), do: {:ok, "Note (not from the user): " <> one_line(text)}

  defp frame_valid(text, from) when is_binary(from) do
    with :ok <- check_from(from) do
      {:ok, "Message from agent \"" <> from <> "\" (not from the user): " <> one_line(text)}
    end
  end

  defp frame_valid(_text, _from), do: {:error, {:invalid_from, :not_a_string}}

  # Rejects control and format characters (including bidi overrides), line
  # and paragraph separators, and quotes.
  defp check_from(from) do
    cond do
      from == "" ->
        {:error, {:invalid_from, :empty}}

      byte_size(from) > @max_from_bytes ->
        {:error, {:invalid_from, :too_long}}

      not String.valid?(from) or Regex.match?(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}"'`]/u, from) ->
        {:error, {:invalid_from, :invalid_characters}}

      true ->
        :ok
    end
  end

  # CRLF first, so it becomes one escaped break. NEL, LS and PS are built from
  # their code points.
  @line_breaks ["\r\n", "\n", "\r", "\v", "\f"] ++
                 Enum.map([0x85, 0x2028, 0x2029], &<<&1::utf8>>)

  # Backslashes are doubled first, so an escape cannot be confused with the
  # same characters in the text. Line breaks become "\n"; every other control
  # or format character (such as U+001E or the bidi override U+202E) becomes
  # a visible "\u{XXXX}".
  defp one_line(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace(@line_breaks, "\\n")
    |> then(&Regex.replace(~r/[\p{Cc}\p{Cf}]/u, &1, fn char -> visible_escape(char) end))
  end

  defp visible_escape(char) do
    <<code::utf8>> = char
    hex = code |> Integer.to_string(16) |> String.pad_leading(4, "0")
    "\\u{" <> hex <> "}"
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # DuplexSession.inject/3 waits up to 5 s for the session, longer than core
  # allows, so it runs in a separate process bounded by `timeout`. The session
  # only writes the line; it never waits for the running turn. A timed-out
  # call can still be written by the session (the outcome is unknown).
  defp inject(pid, line, timeout) do
    caller = self()
    tag = make_ref()

    {worker, mref} =
      spawn_monitor(fn ->
        result =
          try do
            DuplexSession.inject(pid, line)
          catch
            :exit, _reason -> {:error, :closed}
          end

        send(caller, {tag, result})
      end)

    receive do
      {^tag, result} ->
        Process.demonitor(mref, [:flush])
        inject_result(result)

      # The result is sent before the worker exits, so this is a crash.
      {:DOWN, ^mref, :process, ^worker, _reason} ->
        {:error, {:inject_failed, :crashed}}
    after
      timeout ->
        Process.exit(worker, :kill)
        Process.demonitor(mref, [:flush])
        {:error, :timeout}
    end
  end

  defp inject_result(:ok), do: :ok
  defp inject_result({:error, :closed}), do: {:error, :no_active_session}

  defp inject_result({:error, {:unsupported_cli_version, version, min}}),
    do: {:error, {:unsupported, {:cli_version, version, min}}}

  defp inject_result({:error, %ClaudeWrapper.Error{kind: kind}})
       when kind in [:duplex_closed, :terminated],
       do: {:error, :no_active_session}

  defp inject_result({:error, %ClaudeWrapper.Error{kind: kind}}),
    do: {:error, {:inject_failed, kind}}

  # ---------------------------------------------------------------------------
  # Pending requests
  # ---------------------------------------------------------------------------

  # Under core's 2 s limit.
  @request_call_timeout_ms 1_500
  @max_reason_bytes 1024

  # Older supported core versions do not declare these optional callbacks.
  if {:pending_requests, 1} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  @doc """
  List the tool permission requests waiting for an answer, oldest first.

  See "Permission requests" in the module documentation.
  """
  @spec pending_requests(t()) :: {:ok, [GenAgent.Request.t()]} | {:error, term()}
  def pending_requests(%__MODULE__{} = session) do
    with :ok <- check_request_session(session),
         {:ok, requests} <- Duplex.pending_requests(session.duplex, @request_call_timeout_ms) do
      {:ok, Enum.map(requests, &to_request/1)}
    end
  end

  if {:respond, 3} in GenAgent.Backend.behaviour_info(:callbacks),
    do: @impl(GenAgent.Backend)

  @doc """
  Answer one pending tool permission request.

  See "Permission requests" in the module documentation.
  """
  @spec respond(t(), binary(), :allow | {:allow, map()} | {:deny, binary()}) ::
          :ok | {:error, term()}
  def respond(%__MODULE__{} = session, request_id, decision) when is_binary(request_id) do
    with :ok <- check_request_session(session),
         :ok <- check_decision(decision) do
      Duplex.respond(session.duplex, request_id, decision, @request_call_timeout_ms)
    end
  end

  defp check_request_session(%__MODULE__{mode: :duplex, permission_requests: :ask}), do: :ok
  defp check_request_session(%__MODULE__{}), do: {:error, :unsupported}

  # The wrapper JSON-encodes the answer and crashes the session if it cannot.
  defp check_decision(:allow), do: :ok

  defp check_decision({:allow, input}) when is_map(input) do
    if match?({:ok, _json}, Jason.encode(input)), do: :ok, else: {:error, :invalid_decision}
  end

  defp check_decision({:deny, reason})
       when is_binary(reason) and byte_size(reason) <= @max_reason_bytes do
    if String.valid?(reason), do: :ok, else: {:error, :invalid_decision}
  end

  defp check_decision(_decision), do: {:error, :invalid_decision}

  # Built at run time: older supported core versions have no such struct.
  defp to_request(fields) do
    struct!(GenAgent.Request, Map.merge(fields, %{kind: :tool_permission, raw: %{}}))
  end

  # ---------------------------------------------------------------------------
  # Options schema
  # ---------------------------------------------------------------------------

  @permission_modes [:default, :accept_edits, :bypass_permissions, :plan, :dont_ask, :auto] ++
                      [:manual]
  @efforts [:low, :medium, :high, :xhigh, :max]
  @input_formats [:text, :stream_json]
  @output_formats [:text, :json, :stream_json]
  @hermetic_modes [:full, :project]

  # Atom options with a closed set of values.
  @enum_opts [
    input_format: @input_formats,
    output_format: @output_formats,
    permission_mode: @permission_modes,
    effort: @efforts,
    release_env: [:scrub, :inherit],
    prompt_input: [:stdin, :argv],
    permission_prompts: [:host, :none],
    system_prompt_snapshot: [:on, :off],
    mode: [:per_turn, :duplex],
    permission_requests: [:deny, :ask]
  ]
  @enum_keys Keyword.keys(@enum_opts)

  @positive_integer_opts [
    :timeout,
    :idle_timeout_ms,
    :max_line_bytes,
    :max_turns,
    :max_thinking_tokens,
    :permission_request_timeout_ms
  ]

  # Tool results (large file or image reads) arrive as one stdout line, so the
  # wrapper's 1 MiB default fails ordinary turns.
  @default_max_line_bytes 64 * 1024 * 1024

  # Set by the backend or the host, never by users.
  @internal_opts [
    :stream_fn,
    :duplex_start_fn,
    :resume,
    :session_id,
    :continue_session,
    :no_session_persistence
  ]

  # Test seams: functions, so nil is not a value for them.
  @function_opts [:stream_fn, :duplex_start_fn]

  # Affect endpoints, credentials, code that runs, files accessed or permissions.
  @secret_options [
    :agents_json,
    :env,
    :extra_args,
    :mcp_config,
    :plugin_urls,
    :runner_options,
    :settings
  ]
  @sensitive_opts [
    :binary,
    :working_dir,
    :cwd,
    :env,
    :debug_file,
    :system_prompt_file,
    :append_system_prompt_file,
    :permission_mode,
    :permission_requests,
    :permission_request_timeout_ms,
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
    :worktree,
    :runner,
    :runner_options,
    :release_env,
    :extra_args,
    :permission_prompts,
    :allow_dangerously_skip_permissions,
    :restricted,
    :chrome,
    :append_subagent_system_prompt_file
  ]

  @option_docs [
    binary: "Path to the Claude CLI, or :bundled.",
    working_dir: "Directory the CLI runs in.",
    cwd: "Deprecated alias for working_dir.",
    env: "Environment variables as a map or {name, value} list; false unsets one.",
    timeout: "Bound on a whole turn and on each gap in its output, in milliseconds.",
    idle_timeout_ms: "Longest gap between output lines in milliseconds (positive).",
    max_line_bytes: "Largest CLI output line in bytes (positive; default 64 MiB).",
    release_env: "Whether mix release boot variables are removed (:scrub) or kept.",
    runner: "ClaudeWrapper.Runner module that runs the CLI for this agent.",
    runner_options: "Keyword list of options for the runner.",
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
    output_format: "Deprecated: streaming always uses stream-json.",
    input_format: "CLI input format.",
    include_partial_messages: "Stream partial messages. On by default.",
    include_hook_events: "Include hook events in the output.",
    replay_user_messages: "Echo user messages back on the output stream.",
    prompt_suggestions: "Emit prompt suggestions; false turns them off.",
    prompt_input: "Send the prompt on stdin (default) or in argv.",
    permission_prompts: "Where permission prompts go.",
    allow_dangerously_skip_permissions: "Make permission bypass available without enabling it.",
    restricted: "Run in the CLI's restricted mode.",
    chrome: "Turn the Chrome integration on or off.",
    forward_subagent_text: "Include subagent text in the output stream.",
    system_prompt_snapshot: "Control system prompt snapshot reuse.",
    autocompact: "Auto-compaction threshold: :auto or a token count.",
    append_subagent_system_prompt: "Text appended to every subagent's system prompt.",
    append_subagent_system_prompt_file: "File appended to every subagent's system prompt.",
    advisor: "Advisor model.",
    extra_args: "Raw CLI arguments appended to the command.",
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
    mode: "One CLI process per turn (:per_turn) or one kept open across turns (:duplex).",
    stream_fn: "2-arity function replacing ClaudeWrapper.stream/2, for tests.",
    duplex_start_fn: "1-arity function replacing DuplexSession.start_link/1, for tests.",
    permission_requests: "In duplex mode, deny tool permission requests or ask the host.",
    permission_request_timeout_ms: "How long an asked request waits before it is denied."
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
         nullable: name not in @function_opts,
         sensitive: name in @sensitive_opts,
         secret: name in @secret_options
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
    :name,
    :append_subagent_system_prompt,
    :append_subagent_system_prompt_file,
    :advisor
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
    :exclude_dynamic_system_prompt_sections,
    :restricted,
    :allow_dangerously_skip_permissions,
    :forward_subagent_text,
    :chrome
  ]
  @list_opts [:tools, :allowed_tools, :disallowed_tools, :files, :plugin_dirs, :plugin_urls]
  @binary_or_list_opts [:add_dir, :mcp_config, :betas]
  @known_opts @binary_opts ++
                @boolean_opts ++
                @list_opts ++
                @binary_or_list_opts ++
                @enum_keys ++
                @positive_integer_opts ++
                [
                  :binary,
                  :env,
                  :max_budget_usd,
                  :hermetic,
                  :worktree,
                  :runner,
                  :runner_options,
                  :autocompact,
                  :extra_args
                ]

  # Every key start_session/1 accepts; options_schema/0 must describe each.
  @accepted_opts @function_opts ++ @known_opts

  @doc false
  def __option_keys__, do: @accepted_opts

  defp option_type(:binary), do: {[:string, :atom], [:bundled]}
  defp option_type(:worktree), do: {[:boolean, :string], nil}
  defp option_type(:hermetic), do: {[:boolean, :atom], @hermetic_modes}
  defp option_type(key) when key in @enum_keys, do: {:atom, @enum_opts[key]}
  defp option_type(:runner), do: {:atom, nil}
  defp option_type(key) when key in [:runner_options, :extra_args], do: {:list, nil}
  defp option_type(:autocompact), do: {[:integer, :atom], [:auto]}
  defp option_type(:env), do: {[:string_pairs, :map], nil}
  defp option_type(:max_budget_usd), do: {:number, nil}
  defp option_type(key) when key in @function_opts, do: {:any, nil}
  defp option_type(key) when key in @positive_integer_opts, do: {:integer, nil}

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
  defp validate_opt(:duplex_start_fn, v), do: check(:duplex_start_fn, v, is_function(v, 1))
  defp validate_opt(_key, nil), do: :ok

  defp validate_opt(:binary, v), do: check(:binary, v, v == :bundled or is_binary(v))
  defp validate_opt(:worktree, v), do: check(:worktree, v, is_boolean(v) or is_binary(v))

  defp validate_opt(key, v) when key in @enum_keys, do: check(key, v, v in @enum_opts[key])

  defp validate_opt(key, v) when key in @positive_integer_opts,
    do: check(key, v, positive_integer?(v))

  defp validate_opt(:hermetic, v),
    do: check(:hermetic, v, is_boolean(v) or v in @hermetic_modes)

  defp validate_opt(:max_budget_usd, v), do: check(:max_budget_usd, v, is_number(v) and v > 0)
  defp validate_opt(:env, v), do: check(:env, v, valid_env?(v))
  defp validate_opt(:runner, v), do: check(:runner, v, is_atom(v) and not is_boolean(v))
  defp validate_opt(:runner_options, v), do: check(:runner_options, v, unique_keyword?(v))

  defp validate_opt(:autocompact, v),
    do: check(:autocompact, v, v == :auto or positive_integer?(v))

  defp validate_opt(:extra_args, v),
    do: check(:extra_args, v, binary_list?(v) and "--" not in v)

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
      {key, value} -> valid_env_name?(key) and (is_binary(value) or value == false)
      _ -> false
    end)
  end

  defp valid_env_name?(name) when is_atom(name), do: valid_env_name?(Atom.to_string(name))

  defp valid_env_name?(name) when is_binary(name),
    do: name != "" and not String.contains?(name, "=")

  defp valid_env_name?(_name), do: false

  defp positive_integer?(v), do: is_integer(v) and v > 0

  defp unique_keyword?(v),
    do: Keyword.keyword?(v) and Enum.uniq(Keyword.keys(v)) == Keyword.keys(v)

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

  defp check(key, _value, false) when key in @secret_options,
    do: {:error, {:invalid_option, key, :invalid}}

  defp check(key, value, false), do: {:error, {:invalid_option, key, value}}

  defp redact_secret_entries([{key, _value} | rest]) when key in @secret_options,
    do: [{key, :invalid} | redact_secret_entries(rest)]

  defp redact_secret_entries([entry | rest]), do: [entry | redact_secret_entries(rest)]
  defp redact_secret_entries(tail), do: tail

  @system_prompt_keys [:system_prompt, :system, :instructions]

  defp check_system_prompt(opts) do
    present = Enum.filter(@system_prompt_keys, &Keyword.has_key?(opts, &1))

    case Enum.uniq(Enum.map(present, &Keyword.fetch!(opts, &1))) do
      [_first, _second | _] -> {:error, {:conflicting_options, present}}
      _ -> :ok
    end
  end

  @selector_keys [:resume, :continue_session, :session_id, :fork_session]

  # The wrapper raises on these combinations only once the stream is consumed.
  # It applies every occurrence of a repeated key while opts[key] reads the
  # first, so repeats are rejected too.
  defp check_session_selectors(opts) do
    keys = Keyword.keys(opts)

    case Enum.find(keys -- Enum.uniq(keys), &(&1 in @selector_keys)) do
      nil -> check_selector_values(opts)
      key -> {:error, {:duplicate_option, key}}
    end
  end

  defp check_selector_values(opts) do
    selectors =
      Enum.filter([:resume, :continue_session], &(opts[&1] not in [nil, false]))

    check_selectors(selectors, opts[:session_id], opts[:fork_session] == true)
  end

  defp check_selectors([_, _] = both, _session_id, _fork?),
    do: {:error, {:conflicting_options, both}}

  defp check_selectors([], _session_id, true),
    do: {:error, {:invalid_option, :fork_session, true}}

  defp check_selectors([selector], session_id, false) when session_id != nil,
    do: {:error, {:conflicting_options, [:session_id, selector]}}

  defp check_selectors(_selectors, _session_id, _fork?), do: :ok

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

  # The wrapper raises on nil for several options, so nil means unset.
  defp drop_nils(opts), do: Enum.reject(opts, fn {_key, value} -> is_nil(value) end)

  defp normalize_opts(opts) do
    opts =
      opts
      |> Keyword.put_new(:include_partial_messages, true)
      |> Keyword.put_new(:max_line_bytes, @default_max_line_bytes)
      |> normalize_env()

    if Keyword.has_key?(opts, :output_format),
      do: Logger.warning(":output_format is deprecated; streaming always uses stream-json")

    case Keyword.pop(opts, :cwd) do
      {nil, rest} ->
        rest

      {cwd, rest} ->
        Logger.warning(":cwd is deprecated; use :working_dir")
        Keyword.put_new(rest, :working_dir, cwd)
    end
  end

  # The wrapper takes only a list with string names.
  defp normalize_env(opts) do
    case Keyword.fetch(opts, :env) do
      {:ok, env} ->
        Keyword.put(opts, :env, Enum.map(env, fn {name, value} -> {to_string(name), value} end))

      :error ->
        opts
    end
  end

  defp runner_options(opts),
    do: opts[:runner_options] || Application.get_env(:claude_wrapper, :runner_options, [])

  # With runner options the wrapper takes the line bound from them and ignores
  # the config's, so copy it there for Forcola. Other runners may reject a key
  # they do not know. Empty options stay empty: adding one would require a
  # runner that supports evidenced execution.
  defp bound_runner_lines(opts) do
    runner = opts[:runner] || Application.get_env(:claude_wrapper, :runner)

    case {runner, runner_options(opts)} do
      {ClaudeWrapper.Runner.Forcola, [_ | _] = options} ->
        bounded = Keyword.put_new(options, :max_line_bytes, opts[:max_line_bytes])
        Keyword.put(opts, :runner_options, bounded)

      _ ->
        opts
    end
  end

  # With runner options the wrapper reports dropped lines after the result, and
  # GenAgent stops at the first terminal event. Hold a successful result until
  # the stream ends so that a drop becomes the turn's error.
  defp hold_result(stream, false), do: stream

  defp hold_result(stream, true) do
    Stream.transform(stream, fn -> nil end, &hold_event/2, &release_result/1, fn _ -> :ok end)
  end

  defp hold_event(%{kind: :result} = result, nil), do: {[], result}
  defp hold_event(event, nil), do: {[event], nil}

  defp hold_event(%{kind: :error, data: %{data: %{"error" => "lines_dropped"}}} = error, _held),
    do: {[error], :dropped}

  # Anything else after the result would not have been read without the hold.
  defp hold_event(_event, held), do: {[], held}

  defp release_result(%{kind: :result} = result), do: {[result], nil}
  defp release_result(state), do: {[], state}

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

  # ---------------------------------------------------------------------------
  # Duplex mode
  # ---------------------------------------------------------------------------

  # The keys ClaudeWrapper.stream/2 builds its Config from; the rest are query
  # options.
  @wrapper_config_keys [
    :binary,
    :working_dir,
    :env,
    :timeout,
    :idle_timeout_ms,
    :max_line_bytes,
    :release_env,
    :verbose,
    :debug,
    :runner,
    :runner_options
  ]

  # How often a turn asks whether an interrupted one has settled. How long it
  # waits is `Duplex.settle_ms/0`.
  @settle_retry_ms 100

  # Called by the holder when it starts a process. `resume_id` is the id to
  # resume (the session's, or one the holder recorded), or nil.
  defp duplex_start_opts(opts, resume_id) do
    call_opts = merge_resume(opts, resume_id)
    {config_opts, query_opts} = Keyword.split(call_opts, @wrapper_config_keys)

    adapter =
      case Map.fetch(@duplex_adapters, call_opts[:runner]) do
        {:ok, adapter} -> [adapter: adapter]
        :error -> []
      end

    [
      config: ClaudeWrapper.Config.new(config_opts),
      query: ClaudeWrapper.Query.apply_opts(ClaudeWrapper.Query.new(""), query_opts),
      cancel_on_caller_exit: true,
      # The session takes its line bound from here, not from the config.
      adapter_opts: [max_line_bytes: call_opts[:max_line_bytes]]
    ] ++ adapter
  end

  defp turn_timeout(opts), do: opts[:timeout] || :infinity

  # Raw events of one turn on `pid`, as `ClaudeWrapper.StreamEvent` values, so
  # the per-turn checkpoint and translation apply unchanged.
  defp duplex_stream(holder, pid, prompt, timeout) do
    Stream.resource(
      fn -> open_turn(holder, pid, prompt, timeout) end,
      &next_turn_events/1,
      &close_turn/1
    )
  end

  defp open_turn(holder, pid, prompt, timeout) do
    mref = Process.monitor(pid)
    deadline = System.monotonic_time(:millisecond) + Duplex.settle_ms()

    result =
      try do
        # Subscribed before the send, so none of this turn's frames is missed.
        # Each frame carries the ref of the turn it belongs to (nil for none).
        :ok = DuplexSession.subscribe(pid, tag_turns: true)
        send_turn(holder, pid, prompt, timeout, deadline)
      catch
        :exit, _reason -> {:error, :closed}
      end

    case result do
      {:ok, ref} ->
        Duplex.turn_started(holder)
        {:turn, holder, pid, mref, ref}

      {:error, :turn_in_flight} ->
        # The interrupted turn never settled, so this process would refuse
        # every prompt. Close it; the next turn starts one that resumes the
        # conversation.
        Duplex.retire(holder, pid)
        {:failed, pid, mref, :turn_in_flight}

      {:error, reason} ->
        {:failed, pid, mref, reason}
    end
  end

  defp send_turn(holder, pid, prompt, timeout, deadline, marked? \\ false) do
    case DuplexSession.send_async(pid, prompt, timeout) do
      {:ok, ref} ->
        {:ok, ref}

      {:error, %ClaudeWrapper.Error{kind: :turn_in_flight}} ->
        # An interrupted turn is waiting for its result. The holder keeps the
        # time it was first seen busy, so the settle window also runs across
        # turns killed before their own deadline (a short watchdog).
        unless marked?, do: Duplex.busy(holder, pid)

        if System.monotonic_time(:millisecond) < deadline do
          # No frame can be this turn's before its send is accepted, so the
          # interrupted turn's frames are dropped while waiting.
          drop_frames()
          Process.sleep(@settle_retry_ms)
          send_turn(holder, pid, prompt, timeout, deadline, true)
        else
          {:error, :turn_in_flight}
        end

      {:error, %ClaudeWrapper.Error{kind: kind}} when kind in [:duplex_closed, :terminated] ->
        {:error, :closed}

      {:error, %ClaudeWrapper.Error{kind: kind}} ->
        {:error, {:send_failed, kind}}
    end
  catch
    :exit, _reason -> {:error, :closed}
  end

  # Frames are read in arrival order. Those tagged with another turn's ref (an
  # interrupted turn settling) or nil (outside any turn, such as a turn the CLI
  # started on its own) are discarded as they arrive, so the mailbox holds only
  # frames not yet read. The process is subscribed only until close_turn/1.
  defp next_turn_events({:turn, holder, pid, mref, ref} = state) do
    receive do
      # The turn's {:duplex_turn, ref, _} reply follows; close_turn/1 drops it.
      {:claude, ^ref, {:result, %Result{} = result}} ->
        {[result_stream_event(result)], {:done, holder, pid, mref, ref}}

      {:claude, ^ref, frame} ->
        {frame_stream_events(frame), state}

      {:claude, _other_turn, _frame} ->
        {[], state}

      {:duplex_turn, ^ref, {:error, error}} ->
        {[duplex_error_event(turn_error(error))], {:failed_turn, holder, pid, mref}}

      # The session broadcasts the turn's result before this reply, so this
      # completes the turn only if that frame was not tagged with its ref.
      {:duplex_turn, ^ref, {:ok, %Result{} = result}} ->
        {[result_stream_event(result)], {:done, holder, pid, mref, ref}}

      {:duplex_turn, ^ref, {:ok, _other}} ->
        {:halt, {:done, holder, pid, mref, ref}}

      {:DOWN, ^mref, :process, ^pid, _reason} ->
        {[duplex_error_event(:closed)], {:done, pid, nil}}
    end
  end

  defp next_turn_events({:failed, pid, mref, reason}),
    do: {[duplex_error_event(reason)], {:done, pid, mref}}

  defp next_turn_events({:done, _pid, _mref} = state), do: {:halt, state}
  defp next_turn_events({:done, _holder, _pid, _mref, _ref} = state), do: {:halt, state}
  defp next_turn_events({:failed_turn, _holder, _pid, _mref} = state), do: {:halt, state}

  # Stopped before the turn's outcome: interrupt it so the session takes the
  # next prompt.
  defp close_turn({:turn, holder, pid, mref, ref}) do
    safe_call(fn -> DuplexSession.cancel(pid, ref) end)
    Duplex.turn_ended(holder, :abandoned)
    close_turn({:done, pid, mref})
  end

  # Ended on an error, such as the deadline: the CLI may not have settled.
  defp close_turn({:failed_turn, holder, pid, mref}) do
    Duplex.turn_ended(holder, :abandoned)
    close_turn({:done, pid, mref})
  end

  defp close_turn({:failed, pid, mref, _reason}), do: close_turn({:done, pid, mref})

  # Ended on its result frame. The session sends the turn's reply right after
  # that frame, so it is queued here by the time the unsubscribe returns.
  defp close_turn({:done, holder, pid, mref, ref}) do
    Duplex.turn_ended(holder, :settled)
    close_turn({:done, pid, mref})

    receive do
      {:duplex_turn, ^ref, _outcome} -> :ok
    after
      0 -> :ok
    end
  end

  # The session sends no frame after its unsubscribe reply, and the frames it
  # sent before are already queued here, so none is left behind in a process
  # that outlives the turn.
  defp close_turn({:done, pid, mref}) do
    if mref, do: Process.demonitor(mref, [:flush])
    safe_call(fn -> DuplexSession.unsubscribe(pid) end)
    drop_frames()
  end

  defp drop_frames do
    receive do
      {:claude, _turn, _frame} -> drop_frames()
    after
      0 -> :ok
    end
  end

  defp safe_call(fun) do
    fun.()
  catch
    :exit, _reason -> :ok
  end

  defp turn_error(%ClaudeWrapper.Error{kind: :terminated}), do: :closed
  defp turn_error(%ClaudeWrapper.Error{kind: :timeout}), do: :timeout
  defp turn_error(%ClaudeWrapper.Error{kind: kind}), do: {:turn_failed, kind}
  defp turn_error(_error), do: {:turn_failed, :unknown}

  defp frame_stream_events({:system_init, session_id}) do
    data = %{"type" => "system", "subtype" => "init", "session_id" => session_id}
    [%StreamEvent{type: "system", data: data}]
  end

  defp frame_stream_events({tag, %{} = msg}) when tag in [:assistant, :user, :stream_event, :raw],
    do: [%StreamEvent{type: msg["type"], data: msg}]

  defp frame_stream_events({:system, _subtype, %{} = msg}),
    do: [%StreamEvent{type: "system", data: msg}]

  # Unsolicited results, rate limits, transport and control notices.
  defp frame_stream_events(_frame), do: []

  # The result line as the CLI wrote it, as in :per_turn mode.
  defp result_stream_event(%Result{raw: raw}), do: %StreamEvent{type: "result", data: raw}

  # A terminal error for the translator. The reason carries no CLI output.
  defp duplex_error_event(reason) do
    %StreamEvent{type: "error", data: %{"error" => backend_error(duplex_reason(reason))}}
  end

  defp duplex_reason(:closed), do: {:duplex_closed, "the Claude duplex process exited"}
  defp duplex_reason(:timeout), do: {:timeout, "the Claude turn timed out"}

  defp duplex_reason(:turn_in_flight),
    do: {:turn_in_flight, "the interrupted Claude turn did not settle; its process was closed"}

  defp duplex_reason({:send_failed, kind}),
    do: {:duplex_send_failed, "the Claude duplex process rejected the turn (#{kind})"}

  defp duplex_reason({:turn_failed, kind}),
    do: {:duplex_turn_failed, "the Claude duplex turn failed (#{kind})"}

  defp start_failure_message(:holder_down), do: "the Claude duplex holder is not running"

  defp start_failure_message(%ClaudeWrapper.Error{kind: kind}),
    do: "the Claude duplex process could not start (#{kind})"

  defp start_failure_message({:start_raised, message}), do: message
  defp start_failure_message(_reason), do: "the Claude duplex process could not start"

  defp backend_error(reason) do
    if Code.ensure_loaded?(Error),
      do: Error.normalize(:claude, reason),
      else: reason
  end
end
