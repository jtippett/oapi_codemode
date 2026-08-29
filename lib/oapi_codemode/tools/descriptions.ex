defmodule OapiCodemode.Tools.Descriptions do
  @moduledoc """
  Assembles search/execute tool descriptions from registry state. The
  description IS the documentation — every global the sandbox actually
  receives must be declared here, with real names, or the model has to
  guess at them.
  """

  @max_tags 40

  @doc """
  Description for the `search_apis` tool, given `OapiCodemode.Registry.list/1`
  output.

  Teaches the two-step shape the index exists for — filter the schema-free
  index, then `describe` the few operations that survived — including the
  budgets `OapiCodemode.Tools` enforces on `describe`, read from
  `Tools.describe_limits/0` so the numbers here are the numbers the callback
  actually applies.
  """
  @spec search([{String.t(), struct()}]) :: String.t()
  def search(entries) do
    limits = OapiCodemode.Tools.describe_limits()
    api = example_name(entries)

    """
    Search the registered APIs' operation indexes by running JavaScript over
    them, then ask for the detail of the few operations you need. Submit an
    async arrow function; whatever it returns is your result. Only what you
    return enters your context.

    Both steps happen inside one call to this tool:

    1. `specs.<api>.operations` is the whole index as plain data — method,
       path, summary, tags and parameter names, no schemas. Filter it in JS.
    2. `await specs.<api>.describe(id)`, or an array of ids, returns those
       operations in full: parameter schemas, request body, responses,
       security.

    Registered APIs:
    #{Enum.map_join(entries, "\n", &api_line/1)}

    Types:

    interface Operation {        // an index entry: no schemas
      id: string;                // the spec's operationId
      method: string;            // lowercase: "get", "post", ...
      path: string;              // e.g. "/pets/{petId}"
      summary?: string;
      tags: string[];
      params: Array<{ name: string; in: string; required: boolean }>;
    }

    interface Described {        // what describe() returns
      id: string;
      method: string;
      path: string;
      summary: string | null;
      description: string | null;
      tags: string[];
      deprecated: boolean;
      parameters: Array<{ name: string; in: string; required?: boolean; schema?: unknown }>;
      requestBody: { required: boolean; content_type: string; schema: unknown } | null;
      responses: Record<string, unknown> | null;   // keyed by status code
      security: unknown[] | null;                  // names schemes; credentials are server-side
    }

    interface Failed {           // describe() refusing one id
      id: unknown;               // the id you asked for
      error: string;             // why: unknown id, budget spent, batch too big
    }

    declare const specs: Record<string, {
      operations: Operation[];
      describe(ids: string): Promise<Described | Failed>;
      describe(ids: string[]): Promise<Array<Described | Failed>>;
    }>;

    An array of ids always answers with an array of the same length, in the
    same order, one entry per id — so `.map()` over the result is safe even
    when some ids were refused. Refusals are data, never thrown: an id the
    index does not hold comes back as `{ id, error }` naming the nearest ids,
    so one bad id never loses the rest of the batch.

    describe() budgets — filter first, describe only what you need:
      * at most #{limits.max_ids} ids per call. A bigger batch is refused
        whole — every id answers `{ id, error }` and nothing is read, so slice
        your list down to #{limits.max_ids} and call again for the rest;
      * each id costs one call against this run's call limit;
      * one run may resolve #{div(limits.max_bytes, 1024)} KB in total, after
        which every describe answers
        `{ id, error: "describe budget exhausted" }`.

    A schema can carry a marker where the document could not be followed:
    `{ "$circular": name }` for a recursive schema, `{ "$unresolved": ref }`
    for a ref the document does not define (or an external one), and
    `{ "$truncated": true }` for a subtree too big for the run's remaining
    budget.

    Examples:

    // Find operations by keyword across all APIs
    async () => {
      const results = [];
      for (const [apiName, api] of Object.entries(specs)) {
        for (const op of api.operations) {
          const text = `${op.id} ${op.summary ?? ""} ${op.tags.join(" ")} ${op.path}`.toLowerCase();
          if (text.includes("pet")) results.push({ api: apiName, method: op.method.toUpperCase(), path: op.path, id: op.id });
        }
      }
      return results;
    }

    // Then get the full detail of the few you picked
    // (never ask for more ids than one call takes — see the budgets above)
    async () => {
      const ids = specs.#{api}.operations
        .filter(op => op.method === "post")
        .map(op => op.id)
        .slice(0, #{limits.max_ids});
      const described = await specs.#{api}.describe(ids);
      return described.map(op => ({ id: op.id, body: op.requestBody, params: op.parameters }));
    }
    """
  end

  @doc """
  Description for the execute tool, given `OapiCodemode.Registry.list/1` output.

  `policy` is `:read_only` (default) or `:all`. Under `:all` an extra
  paragraph is appended stating that mutating requests are allowed — a host
  that registers a second, mutating tool variant (via `Tools.definitions/1`
  with `policy: :all` and a distinct `:execute_tool_name`) must not leave
  the model to assume the read-only default's restrictions still apply.

  `search_tool_name` is the name of the paired search tool, named so the
  model pairs the right search with the right execute when a host emits
  several search/execute trios under distinct names — pass `nil` when no
  search tool exists for this execute tool to point to (the description
  then makes no claim that one does).
  """
  @spec execute([{String.t(), struct()}], :read_only | :all, String.t() | nil) :: String.t()
  def execute(entries, policy \\ :read_only, search_tool_name \\ "search_apis") do
    """
    Execute JavaScript that calls the registered APIs. #{intro_sentence(search_tool_name)}
    Requests are validated against the spec and credentialed server-side;
    you never handle credentials.

    interface RequestOptions {
      method: "GET" | "POST" | "PUT" | "PATCH" | "DELETE";
      path: string;                        // e.g. "/pets/42" — path only, no host
      query?: Record<string, unknown>;
      body?: unknown;
      contentType?: string;                // default application/json when body present
      rawBody?: boolean;                   // send body as-is, no JSON.stringify#{headers_field(entries)}#{idempotency_field(entries)}
    }

    interface Response { status: number; headers: Record<string, string>; body: unknown; }

    declare const apis: Record<string, { request(opts: RequestOptions): Promise<Response> }>;
    declare const apiNames: string[];   // names of the registered APIs, same keys as `apis`
    #{context_declaration(entries)}
    Available: #{Enum.map_join(entries, ", ", fn {name, _} -> "apis.#{name}" end)}
    #{context_globals(entries)}

    Your code must be an async arrow function that returns the result.
    Promise.all over several requests is fine (they may execute serially).
    #{headers_paragraph(entries)}#{idempotency_paragraph(entries)}
    Example:
    async () => {
      const r = await apis.petstore.request({ method: "GET", path: "/pets", query: { limit: 10 } });
      return r.body;
    }
    #{policy_paragraph(policy)}
    """
  end

  defp intro_sentence(nil), do: "Call apis.<name>.request() for the operation you need."

  defp intro_sentence(search_tool_name),
    do:
      "First use the `#{search_tool_name}` tool to find the right operations, " <>
        "then call apis.<name>.request()."

  defp policy_paragraph(:all) do
    "\nMutating requests are allowed with this tool: POST, PUT, PATCH, and " <>
      "DELETE requests are permitted in addition to GET, and will be sent " <>
      "to the live API. Use this tool only when the user's request actually " <>
      "requires creating, changing, or deleting data."
  end

  defp policy_paragraph(_read_only), do: ""

  # Only declared when some API actually allows header passthrough —
  # advertising a `headers` option the proxy would reject as [policy] on
  # every API would teach the model a lie.
  defp headers_field(entries) do
    if passthrough_names(entries) == [] do
      ""
    else
      "\n  headers?: Record<string, string>;    // only allowlisted names, see below"
    end
  end

  defp headers_paragraph(entries) do
    case passthrough_names(entries) do
      [] ->
        ""

      names ->
        "\nPer-call headers: only these header names are allowed — " <>
          Enum.join(names, ", ") <>
          ". Any other name is rejected before the request is sent.\n"
    end
  end

  # Auto idempotency (James via ele): the model writes nothing in the
  # normal path — mutations are keyed automatically and the key lands in
  # the call log; idempotencyKey exists to REUSE a logged key on a retry
  # whose outcome was unknown. Only advertised when some API configures it.
  defp idempotency_field(entries) do
    if idempotency_configured?(entries) do
      "\n  idempotencyKey?: string;             // only to RETRY: reuse a logged key"
    else
      ""
    end
  end

  defp idempotency_paragraph(entries) do
    if idempotency_configured?(entries) do
      "\nMutating calls are automatically idempotency-keyed; each call's key " <>
        "appears in the result's call log as \"idempotency_key\". To retry a " <>
        "call whose outcome is unknown (status \"in_flight\"), pass that logged " <>
        "key back via idempotencyKey — the upstream will dedupe. Never invent " <>
        "your own key.\n"
    else
      ""
    end
  end

  defp idempotency_configured?(entries) do
    Enum.any?(entries, fn {_, entry} -> entry.config.auto_idempotency_header end)
  end

  # Downcased for display — the proxy matches case-insensitively and
  # forwards downcased, so the description teaches the canonical spelling.
  defp passthrough_names(entries) do
    entries
    |> Enum.flat_map(fn {_, entry} -> entry.config.passthrough_headers end)
    |> Enum.map(&String.downcase/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The worked example types a real API name: a model shown `specs.petstore`
  # when no petstore is registered tends to type it anyway.
  defp example_name([{name, _entry} | _]), do: name
  defp example_name([]), do: "petstore"

  defp api_line({name, entry}) do
    title = entry.cache.title || name
    "- specs.#{name} — #{title}. Tags: #{tags(entry.cache.tags)}"
  end

  defp tags(tags) when length(tags) > @max_tags do
    shown = Enum.take(tags, @max_tags)
    Enum.join(shown, ", ") <> "... (#{length(tags)} total)"
  end

  defp tags(tags), do: Enum.join(tags, ", ")

  # Only declared when some API actually has sandbox globals — an empty
  # `context` global is not injected, so declaring it would be a lie.
  defp context_declaration(entries) do
    if Enum.any?(entries, fn {_, e} -> map_size(e.config.sandbox_globals) > 0 end) do
      "declare const context: Record<string, Record<string, unknown>>;"
    else
      ""
    end
  end

  # Spell out the real access paths (context.<api>.<key>) with the values
  # the host registered — a model shown only a JSON blob tends to invent
  # `context.storeId` and get `undefined`.
  defp context_globals(entries) do
    lines =
      for {name, entry} <- entries,
          map_size(entry.config.sandbox_globals) > 0,
          {key, value} <- Enum.sort(entry.config.sandbox_globals) do
        "  context.#{name}.#{key} = #{Jason.encode!(value)}"
      end

    case lines do
      [] -> ""
      lines -> "Host-provided context values:\n" <> Enum.join(lines, "\n")
    end
  end
end
