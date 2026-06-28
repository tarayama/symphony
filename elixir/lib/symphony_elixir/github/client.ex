defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  GitHub Projects V2 GraphQL client for polling candidate issues.
  """

  require Logger
  alias SymphonyElixir.{Config, Issue}

  @item_page_size 50
  @max_error_body_log_bytes 1_000
  @graphql_endpoint "https://api.github.com/graphql"
  @cache_table :symphony_github_cache

  # ---------------------------------------------------------------------------
  # Project metadata resolution
  # ---------------------------------------------------------------------------

  @resolve_project_query_org """
  query SymphonyResolveProject($owner: String!, $number: Int!) {
    organization(login: $owner) {
      projectV2(number: $number) {
        id
        field(name: "Status") {
          ... on ProjectV2SingleSelectField {
            id
            options { id name }
          }
        }
      }
    }
  }
  """

  @resolve_project_query_user """
  query SymphonyResolveProject($owner: String!, $number: Int!) {
    user(login: $owner) {
      projectV2(number: $number) {
        id
        field(name: "Status") {
          ... on ProjectV2SingleSelectField {
            id
            options { id name }
          }
        }
      }
    }
  }
  """

  # ---------------------------------------------------------------------------
  # Project items query
  # ---------------------------------------------------------------------------

  @project_items_query """
  query SymphonyProjectItems($projectId: ID!, $first: Int!, $after: String) {
    node(id: $projectId) {
      ... on ProjectV2 {
        items(first: $first, after: $after) {
          nodes {
            id
            fieldValues(first: 20) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  name
                  field { ... on ProjectV2SingleSelectField { name } }
                }
              }
            }
            content {
              ... on Issue {
                id
                number
                title
                body
                url
                state
                assignees(first: 10) { nodes { login } }
                labels(first: 30) { nodes { name } }
                createdAt
                updatedAt
              }
            }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }
  """

  # ---------------------------------------------------------------------------
  # Mutations
  # ---------------------------------------------------------------------------

  @update_status_mutation """
  mutation SymphonyUpdateStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
    updateProjectV2ItemFieldValue(input: {
      projectId: $projectId
      itemId: $itemId
      fieldId: $fieldId
      value: { singleSelectOptionId: $optionId }
    }) {
      projectV2Item { id }
    }
  }
  """

  @create_comment_mutation """
  mutation SymphonyCreateComment($subjectId: ID!, $body: String!) {
    addComment(input: {subjectId: $subjectId, body: $body}) {
      commentEdge { node { id } }
    }
  }
  """

  @viewer_query """
  query SymphonyViewer { viewer { login } }
  """

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    with :ok <- validate_config(),
         {:ok, meta} <- project_meta(),
         {:ok, assignee_filter} <- routing_assignee_filter(),
         {:ok, items} <- fetch_all_project_items(meta.project_id) do
      active_set = active_state_set()

      all_issues =
        items
        |> Enum.map(&normalize_item(&1, meta, assignee_filter))
        |> Enum.reject(&is_nil/1)

      issues =
        Enum.filter(all_issues, &(&1.state != nil and MapSet.member?(active_set, normalize_state(&1.state))))

      Logger.info(
        "GitHub poll: #{length(items)} project items, #{length(all_issues)} open issues, #{length(issues)} candidates (active_states=#{inspect(MapSet.to_list(active_set))})" <>
          if(all_issues != [] and issues == [],
            do: " — issue states: #{all_issues |> Enum.map(& &1.state) |> Enum.uniq() |> inspect()}",
            else: ""
          )
      )

      {:ok, issues}
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    state_set =
      state_names
      |> Enum.map(&normalize_state/1)
      |> MapSet.new()

    if MapSet.size(state_set) == 0 do
      {:ok, []}
    else
      with :ok <- validate_config(),
           {:ok, meta} <- project_meta(),
           {:ok, items} <- fetch_all_project_items(meta.project_id) do
        issues =
          items
          |> Enum.map(&normalize_item(&1, meta, nil))
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&(&1.state != nil and MapSet.member?(state_set, normalize_state(&1.state))))

        {:ok, issues}
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    ids = issue_ids |> Enum.uniq() |> MapSet.new()

    if MapSet.size(ids) == 0 do
      {:ok, []}
    else
      with :ok <- validate_config(),
           {:ok, meta} <- project_meta(),
           {:ok, assignee_filter} <- routing_assignee_filter(),
           {:ok, items} <- fetch_all_project_items(meta.project_id) do
        issues =
          items
          |> Enum.map(&normalize_item(&1, meta, assignee_filter))
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&MapSet.member?(ids, &1.id))

        {:ok, issues}
      end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, meta} <- project_meta(),
         {:ok, node_id} <- resolve_issue_node_id(issue_id, meta.project_id),
         {:ok, response} <- graphql(@create_comment_mutation, %{subjectId: node_id, body: body}),
         true <- get_in(response, ["data", "addComment", "commentEdge", "node", "id"]) != nil do
      :ok
    else
      false -> {:error, :comment_create_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, meta} <- project_meta(),
         {:ok, item_id} <- resolve_item_id(issue_id, meta.project_id),
         {:ok, option_id} <- resolve_status_option_id(meta, state_name),
         {:ok, response} <-
           graphql(@update_status_mutation, %{
             projectId: meta.project_id,
             itemId: item_id,
             fieldId: meta.status_field_id,
             optionId: option_id
           }),
         true <-
           get_in(response, ["data", "updateProjectV2ItemFieldValue", "projectV2Item", "id"]) !=
             nil do
      :ok
    else
      false -> {:error, :status_update_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec graphql(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def graphql(query, variables \\ %{}, opts \\ [])
      when is_binary(query) and is_map(variables) do
    request_fun = Keyword.get(opts, :request_fun, &post_graphql/2)
    payload = %{"query" => query, "variables" => variables}

    with {:ok, headers} <- graphql_headers(),
         {:ok, %{status: 200, body: body}} <- request_fun.(payload, headers) do
      {:ok, body}
    else
      {:ok, response} ->
        Logger.error(
          "GitHub GraphQL request failed status=#{response.status}" <>
            github_error_context(payload, response)
        )

        {:error, {:github_api_status, response.status}}

      {:error, reason} ->
        Logger.error("GitHub GraphQL request failed: #{inspect(reason)}")
        {:error, {:github_api_request, reason}}
    end
  end

  # ---------------------------------------------------------------------------
  # Project metadata caching (ETS)
  # ---------------------------------------------------------------------------

  defp project_meta do
    ensure_cache()

    case :ets.lookup(@cache_table, :project_meta) do
      [{:project_meta, meta}] -> {:ok, meta}
      [] -> resolve_and_cache_project_meta()
    end
  end

  defp resolve_and_cache_project_meta do
    tracker = Config.settings!().tracker
    owner = tracker.owner
    number = tracker.project_number

    Logger.info("GitHub: resolving project meta for owner=#{owner} project_number=#{number}")

    with {:ok, meta} <- resolve_project(owner, number) do
      option_names = meta.status_options |> Map.keys() |> Enum.sort()
      Logger.info("GitHub: project resolved (#{meta.owner_type}) status_options=#{inspect(option_names)}")
      ensure_cache()
      :ets.insert(@cache_table, {:project_meta, meta})
      {:ok, meta}
    else
      {:error, reason} = err ->
        Logger.error("GitHub: failed to resolve project: #{inspect(reason)}")
        err
    end
  end

  defp resolve_project(owner, number) do
    case graphql(@resolve_project_query_org, %{owner: owner, number: number}) do
      {:ok, %{"data" => %{"organization" => %{"projectV2" => project}}}} when is_map(project) ->
        parse_project_meta(project, :org)

      _ ->
        case graphql(@resolve_project_query_user, %{owner: owner, number: number}) do
          {:ok, %{"data" => %{"user" => %{"projectV2" => project}}}} when is_map(project) ->
            parse_project_meta(project, :user)

          {:ok, _} ->
            {:error, :project_not_found}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec owner_type() :: :org | :user | nil
  def owner_type do
    ensure_cache()

    case :ets.lookup(@cache_table, :project_meta) do
      [{:project_meta, meta}] -> meta[:owner_type]
      [] -> nil
    end
  end

  defp parse_project_meta(project, owner_type) do
    project_id = project["id"]
    field = project["field"]

    cond do
      is_nil(project_id) ->
        {:error, :project_not_found}

      is_nil(field) or is_nil(field["id"]) ->
        {:error, :status_field_not_found}

      true ->
        options =
          (field["options"] || [])
          |> Map.new(fn opt -> {normalize_state(opt["name"]), opt["id"]} end)

        {:ok,
         %{
           project_id: project_id,
           status_field_id: field["id"],
           status_options: options,
           owner_type: owner_type
         }}
    end
  end

  defp resolve_status_option_id(meta, state_name) do
    case Map.get(meta.status_options, normalize_state(state_name)) do
      nil -> {:error, {:status_option_not_found, state_name}}
      option_id -> {:ok, option_id}
    end
  end

  # ---------------------------------------------------------------------------
  # Item ID resolution (cache backed by fetch)
  # ---------------------------------------------------------------------------

  defp resolve_item_id(issue_id, project_id) do
    ensure_cache()

    case :ets.lookup(@cache_table, {:item, issue_id}) do
      [{{:item, _}, item_id}] ->
        {:ok, item_id}

      [] ->
        with {:ok, items} <- fetch_all_project_items(project_id) do
          item =
            Enum.find(items, fn item ->
              issue_number_from_item(item) == issue_id
            end)

          case item do
            %{"id" => item_id} -> {:ok, item_id}
            _ -> {:error, {:item_not_found, issue_id}}
          end
        end
    end
  end

  defp issue_number_from_item(%{"content" => %{"number" => number}}) when is_integer(number),
    do: to_string(number)

  defp issue_number_from_item(_), do: nil

  # ---------------------------------------------------------------------------
  # Fetching project items
  # ---------------------------------------------------------------------------

  defp fetch_all_project_items(project_id) do
    fetch_project_items_page(project_id, nil, [])
  end

  defp fetch_project_items_page(project_id, after_cursor, acc) do
    variables = %{projectId: project_id, first: @item_page_size, after: after_cursor}

    case graphql(@project_items_query, variables) do
      {:ok, body} ->
        items_data = get_in(body, ["data", "node", "items"])

        case items_data do
          %{"nodes" => nodes, "pageInfo" => page_info} when is_list(nodes) ->
            valid_items = Enum.reject(nodes, &is_nil/1)
            cache_item_ids(valid_items)
            updated_acc = acc ++ valid_items

            if page_info["hasNextPage"] == true and is_binary(page_info["endCursor"]) do
              fetch_project_items_page(project_id, page_info["endCursor"], updated_acc)
            else
              {:ok, updated_acc}
            end

          _ ->
            {:error, :unexpected_project_items_response}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cache_item_ids(items) do
    ensure_cache()

    Enum.each(items, fn item ->
      number = issue_number_from_item(item)

      if is_binary(item["id"]) and is_binary(number) do
        :ets.insert(@cache_table, {{:item, number}, item["id"]})
      end

      node_id = get_in(item, ["content", "id"])

      if is_binary(node_id) and is_binary(number) do
        :ets.insert(@cache_table, {{:node, number}, node_id})
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Issue normalization
  # ---------------------------------------------------------------------------

  defp normalize_item(item, meta, assignee_filter) when is_map(item) do
    content = item["content"]

    if is_map(content) and is_integer(content["number"]) and content["state"] != "CLOSED" do
      number = content["number"]
      assignee = primary_assignee(content)
      status = extract_status(item, meta)

      %Issue{
        id: to_string(number),
        identifier: "##{number}",
        title: content["title"],
        description: content["body"],
        priority: nil,
        state: status,
        branch_name: nil,
        url: content["url"],
        assignee_id: assignee,
        blocked_by: [],
        labels: extract_labels(content),
        assigned_to_worker: assigned_to_worker?(assignee, assignee_filter),
        created_at: parse_datetime(content["createdAt"]),
        updated_at: parse_datetime(content["updatedAt"])
      }
    end
  end

  defp normalize_item(_, _, _), do: nil

  defp extract_status(item, _meta) do
    field_values = get_in(item, ["fieldValues", "nodes"]) || []

    Enum.find_value(field_values, fn
      %{"name" => name, "field" => %{"name" => "Status"}} when is_binary(name) -> name
      _ -> nil
    end)
  end

  defp primary_assignee(%{"assignees" => %{"nodes" => [%{"login" => login} | _]}})
       when is_binary(login),
       do: login

  defp primary_assignee(_), do: nil

  defp extract_labels(%{"labels" => %{"nodes" => labels}}) when is_list(labels) do
    labels
    |> Enum.map(fn
      %{"name" => name} when is_binary(name) -> String.trim(name) |> String.downcase()
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp extract_labels(_), do: []

  # ---------------------------------------------------------------------------
  # Issue node ID resolution (from cache populated by project items query)
  # ---------------------------------------------------------------------------

  defp resolve_issue_node_id(issue_id, project_id) do
    ensure_cache()

    case :ets.lookup(@cache_table, {:node, issue_id}) do
      [{{:node, _}, node_id}] ->
        {:ok, node_id}

      [] ->
        with {:ok, items} <- fetch_all_project_items(project_id) do
          node_id =
            Enum.find_value(items, fn item ->
              if issue_number_from_item(item) == issue_id do
                get_in(item, ["content", "id"])
              end
            end)

          case node_id do
            id when is_binary(id) -> {:ok, id}
            _ -> {:error, {:issue_node_not_found, issue_id}}
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Assignee filtering
  # ---------------------------------------------------------------------------

  defp assigned_to_worker?(_assignee, nil), do: true

  defp assigned_to_worker?(login, %{match_values: match_values})
       when is_binary(login) and is_struct(match_values, MapSet) do
    MapSet.member?(match_values, normalize_state(login))
  end

  defp assigned_to_worker?(_assignee, _filter), do: false

  defp routing_assignee_filter do
    case Config.settings!().tracker.assignee do
      nil -> {:ok, nil}
      assignee -> build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter(assignee) when is_binary(assignee) do
    case String.trim(assignee) |> String.downcase() do
      "" -> {:ok, nil}
      "me" -> resolve_viewer_assignee_filter()
      normalized -> {:ok, %{match_values: MapSet.new([normalized])}}
    end
  end

  defp resolve_viewer_assignee_filter do
    case graphql(@viewer_query) do
      {:ok, %{"data" => %{"viewer" => %{"login" => login}}}} when is_binary(login) ->
        {:ok, %{match_values: MapSet.new([normalize_state(login)])}}

      {:ok, _} ->
        {:error, :missing_github_viewer_identity}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp validate_config do
    tracker = Config.settings!().tracker

    cond do
      is_nil(tracker.api_key) -> {:error, :missing_github_token}
      is_nil(tracker.owner) -> {:error, :missing_github_owner}
      is_nil(tracker.project_number) -> {:error, :missing_github_project_number}
      true -> :ok
    end
  end

  defp active_state_set do
    Config.settings!().tracker.active_states
    |> Enum.map(&normalize_state/1)
    |> MapSet.new()
  end

  defp normalize_state(s) when is_binary(s), do: String.trim(s) |> String.downcase()
  defp normalize_state(_), do: ""

  defp graphql_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_github_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Content-Type", "application/json"}
         ]}
    end
  end

  defp post_graphql(payload, headers) do
    Req.post(@graphql_endpoint,
      headers: headers,
      json: payload,
      connect_options: [timeout: 30_000]
    )
  end

  defp ensure_cache do
    if :ets.info(@cache_table) == :undefined do
      :ets.new(@cache_table, [:set, :public, :named_table])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp github_error_context(payload, response) do
    op =
      case payload do
        %{"query" => q} when is_binary(q) ->
          case Regex.run(~r/(?:query|mutation)\s+(\w+)/, q) do
            [_, name] -> " operation=#{name}"
            _ -> ""
          end

        _ ->
          ""
      end

    body =
      response
      |> Map.get(:body)
      |> summarize_error_body()

    op <> " body=" <> body
  end

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end
end
