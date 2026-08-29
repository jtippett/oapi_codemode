defmodule OapiCodemode.Executor.Mock do
  @moduledoc """
  Test executor: the "sandbox" is an Elixir function you set per test.
  Exercises the plumbing (globals in, callbacks out, results back) without
  a JS runtime.

  `set_response/1` takes `fn code, env -> {:ok, %{value: _, logs: _}} end`.
  There is no JS, so there is no `host` object to build: a test calls the
  named callbacks of `env.callbacks` directly, with the argument list the
  guest would have passed —
  `env.callbacks.request.(["petstore", %{"method" => "GET", "path" => "/pets"}])`,
  `env.callbacks.describe.(["petstore", "createPet"])`.

  M7: this ships in `lib/`, not `test/support/`, on purpose — downstream
  hosts need it to test their own tool wiring without standing up a JS
  engine (hosts configure it as the executor for their whole test env).
  """

  @behaviour OapiCodemode.Executor

  @key {__MODULE__, :response}

  def set_response(fun) when is_function(fun, 2), do: Process.put(@key, fun)

  @impl true
  def run(code, env, _opts) do
    case Process.get(@key) do
      nil -> {:error, :no_mock_response_set}
      fun -> fun.(code, env)
    end
  end
end
