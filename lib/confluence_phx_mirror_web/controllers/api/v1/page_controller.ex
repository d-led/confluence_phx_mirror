defmodule ConfluencePhxMirrorWeb.Api.V1.PageController do
  @moduledoc "Page endpoints: listing, single page, children, descendants, labels, attachments, comments, backlinks."

  use ConfluencePhxMirrorWeb, :controller

  alias ConfluencePhxMirror.Authorization
  alias ConfluencePhxMirror.Catalog
  alias ConfluencePhxMirror.Mirror
  alias ConfluencePhxMirror.Mirror.URLs
  alias ConfluencePhxMirrorWeb.Api.V1.Presenter

  # The listing asks the database for one window and for the total; a mirror
  # with thirty thousand pages answers a page of twenty-five without reading
  # the other twenty-nine thousand.
  def index(conn, params) do
    {start, limit} = pagination(params)
    scope = conn.assigns.current_scope

    case fetch_space_id(params["key"] || params["spaceKey"]) do
      {:ok, space_id} ->
        %{items: pages} = Catalog.recent(scope, limit: limit, offset: start, space_id: space_id)

        json(
          conn,
          Presenter.list(Enum.map(pages, &Presenter.summary/1),
            start: start,
            limit: limit,
            total: Catalog.count_pages(scope, space_id: space_id),
            path: request_path(conn)
          )
        )

      {:error, reason} ->
        error(conn, 404, reason)
    end
  end

  def show(conn, %{"id" => id}) do
    with_page(conn, id, fn page -> json(conn, Presenter.page(page)) end)
  end

  def children(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      items =
        page
        |> Mirror.children(filter: readable_pages(conn))
        |> Enum.map(&Presenter.summary/1)

      json(
        conn,
        Presenter.list(items,
          start: 0,
          limit: length(items),
          total: length(items),
          path: request_path(conn)
        )
      )
    end)
  end

  def ancestors(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      items =
        page
        |> Mirror.ancestor_pages(filter: readable_pages(conn))
        |> Enum.map(&Presenter.summary/1)

      json(
        conn,
        Presenter.list(items,
          start: 0,
          limit: length(items),
          total: length(items),
          path: request_path(conn)
        )
      )
    end)
  end

  def descendants(conn, %{"id" => id} = params) do
    with_page(conn, id, fn page ->
      {start, limit} = pagination(params)

      %{items: pages, total: total} =
        Mirror.descendants(page, start: start, limit: limit, filter: readable_pages(conn))

      json(
        conn,
        Presenter.list(Enum.map(pages, &Presenter.descendant(&1, page)),
          start: start,
          limit: limit,
          total: total,
          path: request_path(conn)
        )
      )
    end)
  end

  def labels(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      results =
        page.labels
        |> Enum.map(&%{"name" => &1, "prefix" => "global"})

      json(conn, %{
        "results" => results,
        "size" => length(results),
        "_links" => %{"base" => ConfluencePhxMirrorWeb.Endpoint.url()}
      })
    end)
  end

  def attachments(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      items =
        page
        |> Mirror.attachments()
        |> Enum.map(&%{&1 | page: page})
        |> Enum.map(&Presenter.attachment/1)

      json(
        conn,
        Presenter.list(items,
          start: 0,
          limit: length(items),
          total: length(items),
          path: request_path(conn)
        )
      )
    end)
  end

  def comments(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      items = page |> Mirror.comments() |> Enum.map(&Presenter.comment/1)

      json(
        conn,
        Presenter.list(items,
          start: 0,
          limit: length(items),
          total: length(items),
          path: request_path(conn)
        )
      )
    end)
  end

  def backlinks(conn, %{"id" => id}) do
    with_page(conn, id, fn page ->
      items =
        page
        |> Mirror.backlinks(filter: readable_pages(conn))
        |> Enum.map(&Presenter.summary/1)

      json(
        conn,
        Presenter.list(items,
          start: 0,
          limit: length(items),
          total: length(items),
          path: request_path(conn)
        )
      )
    end)
  end

  def by_path(conn, params) do
    with {id, ""} <- Integer.parse(to_string(params["id"])),
         {:ok, page} <-
           Authorization.find_page(
             conn.assigns.current_scope,
             params["space"] || params["spaceKey"],
             id
           ) do
      json(conn, Presenter.page(page))
    else
      _ -> error(conn, 404, "Page is not mirrored.")
    end
  end

  defp fetch_space_id(nil), do: {:ok, nil}

  defp fetch_space_id(space_key) do
    case Mirror.find_space(space_key) do
      {:ok, space} -> {:ok, space.id}
      {:error, :not_found} -> {:error, "Space #{space_key} is not mirrored."}
    end
  end

  defp with_page(conn, id, fun) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, page} <- Mirror.find_page(id),
         true <- readable?(conn, page) do
      fun.(page)
    else
      _ -> error(conn, 404, "Page #{id} is not mirrored.")
    end
  end

  # The API answers as the caller: a page the reader may not open is not
  # mirrored as far as that reader is concerned, exactly like the HTML view.
  # Every list below is filtered the same way, because a page that may be read
  # can still name children, ancestors or backlinks that may not.
  defp readable?(conn, page), do: Authorization.can_read_page?(conn.assigns.current_scope, page)

  defp readable_pages(conn),
    do: &Authorization.restrict_pages(&1, conn.assigns.current_scope)

  defp pagination(params) do
    start = parse_int(params["start"], 0)
    limit = params["limit"] |> parse_int(25) |> min(100) |> max(1)
    {max(start, 0), limit}
  end

  defp parse_int(nil, default), do: default

  defp parse_int(value, default) do
    case Integer.parse(to_string(value)) do
      {number, _} -> number
      :error -> default
    end
  end

  defp request_path(conn), do: "/" <> Enum.join(conn.path_info, "/")

  defp error(conn, status, message) do
    conn |> put_status(status) |> json(%{error: "not_found", message: message})
  end

  @doc false
  def page_url(page),
    do: URLs.page_path(page.space.key, page.confluence_id, page.slug)
end
