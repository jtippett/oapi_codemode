defmodule OapiCodemode.Executor.ZapCode do
  @moduledoc """
  In-process executor on [ex_zapcode](https://github.com/jtippett/ex_zapcode),
  a pure-Rust TypeScript-subset interpreter shipped as a NIF. Like
  `OapiCodemode.Executor.SafeJS` it deploys as nothing but a hex dependency
  — no subprocess, no runtime binary in the image, no container config —
  and bounds live guest memory (`limits: %{max_memory: bytes}`).

  **`Executor.SafeJS` is the recommended executor and this one is not a
  drop-in equal**: search over real specs is engine-blocked here (container
  copy semantics make scans O(n²)), the TypeScript subset is partial (no
  regex, see below), and only execute is exercised end to end. Reach for it
  when zapcode's interpreter is wanted for its own reasons; otherwise use
  SafeJS.

  The engine has no host bindings at all (no filesystem/network/env), so
  the named callbacks are the sandbox's only door out, same as every other
  executor. Guest code suspends at each host call (zapcode's start/resume
  model), the callback runs in Elixir, and the run resumes with its return
  value. The `host` and `apis` objects are built by a JS preamble prepended
  to the code — one `host` entry per named callback, one `apis` entry per
  `globals["apiNames"]` name — each forwarding to an external function
  registered under the callback's name.

  Requires zapcode >= engine commit eaa546a: earlier revisions clobber the
  `apis` base variable on the second namespaced call and cannot snapshot
  with a pending builtin call (Promise.all) on the operand stack — both
  found integrating this module, both covered by regression tests here.

  Known divergences from `OapiCodemode.Executor.SafeJS`, all inherent to
  the engine rather than this module (SafeJS shares only the first):

    * **Callbacks are serial.** `Promise.all` over api calls works but
      resolves one call at a time (accepted zapcode constraint):
      wall-clock for N calls is the sum, not the max. Same as SafeJS;
      `Executor.Deno` is the one that dispatches concurrently.
    * **Callback errors abort the run.** `resume` can only inject a return
      value, not a throwable, so a raising callback comes back to the model
      as this run's `{:error, %{message: ..., logs: ...}}` instead of a JS
      exception the guest could catch.
    * **Logs are partial.** zapcode-core does not capture stdout produced
      after a resume, and its error tuple carries no stdout — so
      `console.log` output after the first API call, or in a failing
      segment, is dropped. Output before the first suspension is captured.
    * **`host.<name>` forwarders take exactly two arguments** — the arity
      both library callbacks use — because rest-parameter support in the
      subset is unverified. A future callback with a different arity needs
      the preamble widened here; the other executors spread.
    * **No regex.** Regex literals are rejected at parse time; guest code
      must filter with `.includes()`/`.startsWith()`/`.endsWith()`. (This
      is true here and only here — SafeJS runs regex fine, and the emitted
      tool descriptions do not teach the restriction.)

  Timeout is a wall-clock deadline enforced at every suspension point, and
  the engine's own `max_duration_secs` (set to the same `:timeout`) bounds
  guest execution inside a segment — so a run that never suspends is cut by
  the engine at `timeout`, and one that suspends is cut at the first
  suspension past the deadline. Worst case is just under 2× `timeout` (a
  segment entered right before the deadline gets a fresh engine allowance).
  A callback still in flight at the deadline is killed before returning —
  it runs in an unlinked, monitored worker precisely so it can be cancelled
  and so nothing (EXITs, DOWNs, straggler replies) leaks into a trap_exit
  caller's mailbox after `run/3` returns.

  Callback results are round-tripped through JSON before entering the
  sandbox, keeping the behaviour's JSON-native boundary guarantee exact.
  """

  @behaviour OapiCodemode.Executor

  # ex_zapcode is an optional dep: consumers who never select this executor
  # compile without it, and these remote calls must not warn there.
  @compile {:no_warn_undefined, ExZapcode}

  @impl true
  def run(code, env, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    deadline = System.monotonic_time(:millisecond) + timeout

    limits =
      opts
      |> Keyword.get(:limits, %{})
      |> Map.put_new(:max_duration_secs, timeout / 1000)

    api_names = env.globals |> Map.get("apiNames", []) |> Enum.map(&to_string/1)
    hosts = Map.new(env.callbacks, fn {name, fun} -> {external_fn(name), fun} end)

    full_code =
      preamble(api_names, env.callbacks) <>
        "\nconst __oapi_main = " <> code <> "\n;await __oapi_main();"

    full_code
    |> ExZapcode.start(inputs: env.globals, functions: Map.keys(hosts), limits: limits)
    |> loop(hosts, "", deadline, timeout)
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  end

  defp external_fn(name), do: "__oapi_" <> to_string(name)

  # Every entry closes over its own name, so the callback always learns
  # which API the guest addressed. Names are embedded via JSON encoding —
  # they come from host registration, but a quoted key means an exotic
  # name can't break out of the preamble.
  #
  # The `host` forwarders take exactly two arguments — the arity both
  # library callbacks use — rather than rest parameters, whose support in
  # zapcode's TypeScript subset is unverified (see the divergences above).
  defp preamble(api_names, callbacks) do
    host_literal(Map.keys(callbacks)) <> "\n" <> apis_literal(api_names, callbacks)
  end

  defp host_literal(names) do
    literal("host", names, fn name ->
      "  #{Jason.encode!(to_string(name))}: async (a, b) => await #{external_fn(name)}(a, b)"
    end)
  end

  defp apis_literal(api_names, callbacks) do
    available? = Map.has_key?(callbacks, :request)

    literal("apis", api_names, fn name ->
      key = Jason.encode!(name)
      "  #{key}: { request: #{request_thunk(available?, key)} }"
    end)
  end

  defp request_thunk(true, key),
    do: "async (o) => await #{external_fn(:request)}(#{key}, o)"

  # A run with no `:request` callback (a search run) still gets `apis` if it
  # was given api names: calling it must say what is missing. Throws a string,
  # not an `Error` — the subset has no `Error` constructor (the other
  # executors throw a real one).
  defp request_thunk(false, _key),
    do: ~s|() => { throw "request is not available for this run"; }|

  defp literal(binding, [], _entry), do: "const #{binding} = {};"

  defp literal(binding, names, entry),
    do: "const #{binding} = {\n" <> Enum.map_join(names, ",\n", entry) <> "\n};"

  defp loop(progress, hosts, acc, deadline, timeout) do
    case progress do
      {:complete, value, out} ->
        {:ok, %{value: value, logs: to_logs(acc <> out)}}

      {:function_call, fn_name, args, snapshot, out} ->
        acc = acc <> out
        remaining = deadline - System.monotonic_time(:millisecond)

        with true <- remaining > 0 || :deadline,
             {:ok, value} <- dispatch(fn_name, args, hosts, remaining) do
          snapshot |> ExZapcode.resume(value) |> loop(hosts, acc, deadline, timeout)
        else
          :deadline -> {:error, {:timeout, timeout}}
          :callback_timeout -> {:error, {:timeout, timeout}}
          {:error, message} -> {:error, %{message: message, logs: to_logs(acc)}}
        end

      # Plain-map __struct__ matches, not %ExZapcode.Exception{} — struct
      # expansion needs the module at compile time, and ex_zapcode is an
      # optional dep no consumer has, so the struct form makes this library
      # uncompilable as a dependency (Elixir 1.20 type checking hard-errors
      # on an undefined struct; plain remote calls only warn).
      {:error, %{__struct__: ExZapcode.Exception, type: :timeout}} ->
        {:error, {:timeout, timeout}}

      {:error, %{__struct__: ExZapcode.Exception, type: type, message: message}} ->
        {:error, %{message: "#{type}: #{message}", logs: to_logs(acc)}}
    end
  end

  # The callback runs in an unlinked, monitored worker so a wedged one can
  # be killed at the deadline (contract: cancel outstanding callback work
  # before returning a timeout) and so no exit signal reaches a trap_exit
  # caller. Selective receives + demonitor flush + a final drain mean
  # nothing the worker ever sends outlives this call.
  defp dispatch(fn_name, args, hosts, remaining) do
    parent = self()
    ref = make_ref()

    {worker, mon} = spawn_monitor(fn -> send(parent, {ref, safe_call(fn_name, args, hosts)}) end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^worker, reason} ->
        {:error, "host callback exited: #{inspect(reason)}"}
    after
      remaining ->
        Process.exit(worker, :kill)
        Process.demonitor(mon, [:flush])
        drain(ref)
        :callback_timeout
    end
  end

  defp safe_call(fn_name, args, hosts) do
    case Map.fetch(hosts, fn_name) do
      # The round-trip pins the behaviour's JSON-native boundary: whatever
      # the callback returns enters the sandbox exactly as JSON data would
      # (atom keys become strings, non-JSON terms fail here as a structured
      # error instead of surprising the guest).
      {:ok, fun} ->
        {:ok, fun.(args) |> Jason.encode!() |> Jason.decode!()}

      # Unreachable in practice: `run/3` starts the VM with
      # `functions: Map.keys(hosts)`, so the only names the guest can call
      # are the ones this map holds. Kept because the two would have to be
      # wired the same way forever for that to hold, and a mismatch should
      # read as a refusal to the guest rather than a FunctionClauseError
      # crossing the callback boundary.
      :error ->
        {:error, "#{fn_name} is not available for this run"}
    end
  rescue
    e -> {:error, Exception.message(e) |> String.split("\n") |> hd()}
  end

  defp drain(ref) do
    receive do
      {^ref, _} -> drain(ref)
    after
      0 -> :ok
    end
  end

  defp to_logs(""), do: []
  defp to_logs(out), do: out |> String.split("\n") |> Enum.reject(&(&1 == ""))
end
