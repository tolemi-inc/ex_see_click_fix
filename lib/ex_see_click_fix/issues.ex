defmodule ExSeeClickFix.Issues do
  require Logger

  alias ExSeeClickFix.Pagination

  @resource "issues"

  # The API rejects any request with page > 25 ("page cannot be greater than
  # 25"), even though the pagination metadata keeps advertising further pages.
  @page_limit 25

  @doc """
  Streams all issues, transparently working around the API's page limit.

  Results are requested sorted by `created_at` ascending. Whenever the next
  page would exceed the page limit, a new query window is opened with
  `after` set to the newest `created_at` seen so far, which resets pagination.
  `after` is inclusive (`created_at >= after`), so issues at the window
  boundary are returned twice and deduplicated by id.

  Options are passed through to the API, except:

    * `:page_limit` - deepest page requested per window, defaults to 25
    * `:sort` / `:sort_direction` - always overridden with `created_at` ASC,
      required for the cursor to advance
  """
  def stream_list(client, options \\ []) do
    {page_limit, options} = Keyword.pop(options, :page_limit, @page_limit)

    options =
      options
      |> Keyword.put_new(:per_page, 100)
      |> Keyword.merge(sort: "created_at", sort_direction: "ASC")

    Stream.resource(
      fn ->
        %{
          options: options,
          page_limit: page_limit,
          pagination: nil,
          page: nil,
          window_after: nil,
          cursor: nil,
          seen_ids: MapSet.new()
        }
      end,
      fn meta ->
        case advance(meta) do
          :halt -> {:halt, meta}
          {:ok, meta} -> fetch_page(client, meta)
        end
      end,
      fn _ -> :ok end
    )
  end

  defp advance(%{pagination: nil} = meta), do: {:ok, meta}

  defp advance(%{pagination: pagination, page_limit: page_limit} = meta) do
    cond do
      not Pagination.has_next_page?(pagination) ->
        :halt

      Pagination.next_page(pagination) <= page_limit ->
        {:ok, %{meta | page: Pagination.next_page(pagination)}}

      true ->
        next_window(meta)
    end
  end

  defp next_window(%{cursor: cursor, window_after: window_after} = meta) do
    if is_nil(cursor) or cursor == window_after do
      raise "cannot page past page #{meta.page_limit}: " <>
              "created_at cursor is stuck at #{inspect(cursor)}"
    end

    Logger.info("page limit reached - starting new window after #{cursor}")

    {:ok, %{meta | window_after: cursor, page: nil, pagination: nil}}
  end

  defp fetch_page(client, meta) do
    case request(client, build_query(meta)) do
      {:ok, %{status: 200} = response} ->
        pagination = get_pagination(response)

        issues =
          response
          |> get_issues()
          |> Enum.reject(&MapSet.member?(meta.seen_ids, &1.id))

        Logger.info(
          "pulled #{Pagination.progress(pagination)} / #{Pagination.entries(pagination)}"
        )

        {issues, %{track_cursor(meta, issues) | pagination: pagination}}

      {:ok, response} ->
        raise "Something went south: #{inspect(response)}"
    end
  end

  defp build_query(%{options: options, window_after: window_after, page: page}) do
    options
    |> merge_unless_nil(:after, window_after && DateTime.to_iso8601(window_after))
    |> merge_unless_nil(:page, page)
  end

  defp merge_unless_nil(options, _key, nil), do: options
  defp merge_unless_nil(options, key, value), do: Keyword.merge(options, [{key, value}])

  # Remembers the newest created_at seen (the next window's `after` cursor)
  # and the ids of the issues carrying that exact timestamp, so the inclusive
  # boundary of the next window can be deduplicated.
  defp track_cursor(meta, issues) do
    Enum.reduce(issues, meta, fn
      %{created_at: nil}, meta ->
        meta

      issue, %{cursor: cursor, seen_ids: seen_ids} = meta ->
        cond do
          is_nil(cursor) or DateTime.compare(issue.created_at, cursor) == :gt ->
            %{meta | cursor: issue.created_at, seen_ids: MapSet.new([issue.id])}

          DateTime.compare(issue.created_at, cursor) == :eq ->
            %{meta | seen_ids: MapSet.put(seen_ids, issue.id)}

          true ->
            meta
        end
    end)
  end

  def list(client, options \\ []) do
    with {:ok, response} <- request(client, options) do
      get_issues(response)
    end
  end

  defp get_issues(%{body: body}) do
    Map.get(body, @resource)
    |> ExSeeClickFix.Issue.build_list()
  end

  defp get_pagination(%{body: body}) do
    result =
      get_in(body, ["metadata", "pagination"])
      |> Pagination.build()

    case result do
      {:ok, pagination} ->
        pagination

      {:error, error} ->
        Logger.error(inspect(error))
        raise "unexpected pagination"
    end
  end

  def request(client, options \\ []) do
    default_options = [per_page: 100, sort: "created_at", sort_direction: "DESC"]
    query = Keyword.merge(default_options, options)

    ExSeeClickFix.Request.get(client, @resource, query: query)
  end
end
