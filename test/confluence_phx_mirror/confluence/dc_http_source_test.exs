defmodule ConfluencePhxMirror.Confluence.DcHttpSourceTest do
  @moduledoc """
  The Data Center client: where it sends its requests, how it authenticates, how
  it pages, and how it reads what a DC install actually answers.

  The fixtures are the shapes the 10.2.22 sandbox returned rather than the
  published schemas, which describe several of these answers as stubs (a `User`
  with no `username`, a `Subject` with no identity at all).
  """
  use ExUnit.Case, async: false

  alias ConfluencePhxMirror.Confluence.DcHttpSource
  alias ConfluencePhxMirror.TestConfig

  @base_url "http://dc.example.test"

  setup do
    put_config([])
    :ok
  end

  defp put_config(opts) do
    base = [
      base_url: @base_url,
      api_token: "dc-pat",
      retries: 2,
      retry_backoff_ms: 0,
      throttle_retries: 2,
      throttle_backoff_ms: 0,
      req_options: [plug: {Req.Test, __MODULE__}]
    ]

    TestConfig.put(DcHttpSource, Keyword.merge(base, opts))
  end

  defp stub(fun), do: Req.Test.stub(__MODULE__, fun)

  defp space_json(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => 42,
        "key" => "ds",
        "name" => "Demonstration Space",
        "type" => "global",
        "description" => %{"plain" => %{"value" => "A demo space"}},
        "homepage" => %{"id" => 77},
        "metadata" => %{
          "labels" => %{"results" => [%{"prefix" => "team", "name" => "demo"}]}
        },
        "_links" => %{"webui" => "/display/ds"}
      },
      overrides
    )
  end

  # One file as the install lists it: `when` is version's own timestamp, which
  # is where a file's age comes from.
  defp attachment_json(opts) do
    id = Keyword.fetch!(opts, :id)

    %{
      "id" => id,
      "title" => "diagram.svg",
      "extensions" => %{"mediaType" => "image/svg+xml", "fileSize" => 2048},
      "version" => %{"number" => 2, "when" => Keyword.get(opts, :when)},
      "_links" => %{"download" => "/download/attachments/1002/#{id}/diagram.svg"}
    }
  end

  # One piece of content as the install answers it: the shape Cloud's parser
  # wants, so the DC client can be asked what it makes of it.
  defp content_json(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "1002",
        "type" => "page",
        "status" => "current",
        "title" => "Architecture Overview",
        "version" => %{
          "number" => 17,
          "when" => "2026-10-20T08:10:00.000Z",
          "by" => %{"displayName" => "Jane Doe", "accountId" => "acc-jane"}
        },
        "body" => %{
          "storage" => %{"value" => "<p>Storage</p>"},
          "export_view" => %{"value" => "<p>View</p>"}
        },
        "metadata" => %{"labels" => %{"results" => [%{"name" => "design"}]}},
        "history" => %{"createdDate" => "2026-10-01T09:00:00.000Z"},
        "_links" => %{"webui" => "/display/ds/Architecture+Overview"}
      },
      overrides
    )
  end

  describe "where the requests go" do
    test "the install's own URL plus /rest/api, with no /wiki anywhere" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/space"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a context path is the operator's statement, not a guess" do
      put_config(base_url: "https://wiki.example.test/confluence")

      stub(fn conn ->
        assert conn.request_path == "/confluence/rest/api/space"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a base URL that already names the REST root is not given a second one" do
      put_config(base_url: @base_url <> "/rest/api")

      stub(fn conn ->
        assert conn.request_path == "/rest/api/space"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a space is read into the mirror's own shape" do
      stub(fn conn -> Req.Test.json(conn, %{"results" => [space_json()]}) end)

      assert {:ok, [space]} = DcHttpSource.spaces([])

      assert space.key == "ds"
      assert space.name == "Demonstration Space"
      assert space.homepage_id == 77
      assert space.labels == ["demo"]
    end
  end

  describe "the content it reads" do
    test "a space's pages and blog posts arrive as the mirror's own page shape" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/content"

        {results, blogposts} =
          if conn.params["type"] == "blogpost",
            do: {[content_json(%{"id" => "1009", "type" => "blogpost"})], []},
            else: {[content_json()], []}

        Req.Test.json(conn, %{"results" => results ++ blogposts})
      end)

      assert {:ok, pages} = DcHttpSource.pages("ds", [])

      assert [%{id: 1002, title: "Architecture Overview", labels: ["design"]} | _] = pages
      assert Enum.any?(pages, &(&1.type == "blogpost"))
    end

    test "the ids alone, without reading the pages" do
      stub(fn conn ->
        types = if conn.params["type"] == "blogpost", do: "blogpost", else: "page"

        Req.Test.json(conn, %{
          "results" => [%{"id" => if(types == "page", do: "1002", else: "1009")}]
        })
      end)

      assert {:ok, %{page: [1002], blogpost: [1009]}} = DcHttpSource.page_ids("ds", [])
    end

    test "a window of change is read as the CQL the install answers" do
      since = ~U[2026-10-01 00:00:00Z]

      stub(fn conn ->
        assert conn.request_path == "/rest/api/content/search"
        assert conn.params["cql"] =~ "lastmodified >="
        Req.Test.json(conn, %{"results" => [content_json()]})
      end)

      assert {:ok, pages} = DcHttpSource.changed_since(since, [])
      assert Enum.any?(pages, &(&1.id == 1002))
    end

    test "a comment comes back with the file pasted into it" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/content/1002/child/comment" ->
            Req.Test.json(conn, %{
              "results" => [
                content_json(%{
                  "id" => "7001",
                  "type" => "comment",
                  "title" => "Re: Architecture Overview",
                  "container" => %{"id" => "1002"}
                })
              ]
            })

          "/rest/api/content/search" ->
            Req.Test.json(conn, %{
              "results" => [
                %{
                  "id" => "att7002",
                  "title" => "screenshot.png",
                  "extensions" => %{"mediaType" => "image/png", "fileSize" => 8},
                  "version" => %{"number" => 1},
                  "container" => %{"id" => "7001"},
                  "_links" => %{"download" => "/download/attachments/1002/att7002/screenshot.png"}
                }
              ]
            })
        end
      end)

      assert {:ok, [comment]} = DcHttpSource.comments(1002, [])
      assert comment.id == 7001
      assert [file] = comment.attachments
      assert file.filename == "screenshot.png"
    end

    test "a page's restrictions are read from the operation route" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/content/1002/restriction/byOperation/read"

        Req.Test.json(conn, %{
          "restrictions" => %{
            "user" => %{"results" => [%{"accountId" => "acc-jane"}]},
            "group" => %{"results" => [%{"name" => "confluence-users"}]}
          }
        })
      end)

      assert {:ok, restrictions} = DcHttpSource.restrictions(1002, [])

      assert %{subject_type: "user", subject_key: "acc-jane"} in restrictions
      assert %{subject_type: "group", subject_key: "confluence-users"} in restrictions
    end

    test "a probe against settings nobody saved leaves the configuration as it was" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/user/current"
        Req.Test.json(conn, %{"displayName" => "Jane Doe", "username" => "jdoe"})
      end)

      before = Application.get_env(:confluence_phx_mirror, DcHttpSource)

      assert {:ok, %{}} =
               DcHttpSource.probe(
                 base_url: @base_url,
                 api_token: "dc-pat",
                 req_options: [plug: {Req.Test, __MODULE__}]
               )

      assert Application.get_env(:confluence_phx_mirror, DcHttpSource) == before
    end
  end

  describe "credentials" do
    test "a personal access token is sent as a bearer token" do
      stub(fn conn ->
        assert header(conn, "authorization") == "Bearer dc-pat"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a username and password are used when no token is configured" do
      put_config(api_token: nil, username: "admin", password: "admin")

      stub(fn conn ->
        assert header(conn, "authorization") ==
                 "Basic " <> Base.encode64("admin:admin")

        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a session cookie is sent as it was recorded" do
      put_config(api_token: nil, cookie: "JSESSIONID=abc123")

      stub(fn conn ->
        assert header(conn, "cookie") == "JSESSIONID=abc123"
        assert header(conn, "authorization") == nil
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    # A browser's cookie table shows the session's *value*, and a value sent as
    # the whole `Cookie` header names no cookie: Confluence answers it with "Client
    # must be authenticated to access this resource", which reads like a wrong
    # credential rather than an unread one.
    test "a session cookie pasted as its value alone is sent as a named cookie" do
      put_config(api_token: nil, cookie: "abc123")

      stub(fn conn ->
        assert header(conn, "cookie") == "JSESSIONID=abc123"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a whole cookie line copied out of a request is read as its cookies" do
      put_config(api_token: nil, cookie: "Cookie: JSESSIONID=abc123")

      stub(fn conn ->
        assert header(conn, "cookie") == "JSESSIONID=abc123"
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    # An expired session and a token the site ignores answer the same 401, and
    # the line has to say which of them the client presented.
    test "a refusal says which credential the request was signed in with" do
      put_config(api_token: nil, cookie: "abc123")

      stub(fn conn ->
        conn
        |> Req.Test.json(%{"message" => "Client must be authenticated"})
        |> Map.put(:status, 401)
      end)

      assert {:error, {:unauthorized, _}} = DcHttpSource.spaces([])

      # The log ring is shared with every test that runs beside this one, so the
      # line asked about is the newest 401 rather than the first.
      line =
        ConfluencePhxMirror.Sync.Log.entries()
        |> Enum.filter(&(&1.message =~ " 401 "))
        |> List.last()

      assert line.message =~ "signed in with a session cookie"
    end

    test "a token outranks a cookie left over from a browser session" do
      put_config(cookie: "JSESSIONID=abc123")

      stub(fn conn ->
        assert header(conn, "authorization") == "Bearer dc-pat"
        assert header(conn, "cookie") == nil
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "neither is sent when neither is configured" do
      put_config(api_token: nil)

      stub(fn conn ->
        assert header(conn, "authorization") == nil
        Req.Test.json(conn, %{"results" => []})
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end
  end

  # The one call that answers "does this connection work, and as whom?" before a
  # sync is pointed at a site — what `mix confluence.probe` runs.
  describe "the probe" do
    test "names the account the install reports, and the door the request went through" do
      put_config(api_token: nil, cookie: "abc123")

      stub(fn conn ->
        assert conn.request_path == "/rest/api/user/current"
        assert header(conn, "cookie") == "JSESSIONID=abc123"

        Req.Test.json(conn, %{
          "username" => "admin",
          "email" => "a@dmin.com",
          "userKey" => "2c968083a255059201a25506b66e0000"
        })
      end)

      assert {:ok, info} = DcHttpSource.probe()

      assert info.base_url == @base_url
      assert info.display_name == "admin"
      assert info.email == "a@dmin.com"
      assert info.account_id == "2c968083a255059201a25506b66e0000"
      assert info.door == "a session cookie"
    end

    test "hands the refusal back with the site's own words, for the task to name" do
      put_config(api_token: nil, cookie: "abc123")

      stub(fn conn ->
        conn
        |> Req.Test.json(%{"message" => "Client must be authenticated to access this resource."})
        |> Map.put(:status, 401)
      end)

      assert {:error, {:unauthorized, body}} = DcHttpSource.probe()
      assert body =~ "Client must be authenticated"
    end
  end

  describe "a space's permission grants" do
    test "are read from the space itself, wherever the site spells them" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/space/ds"
        assert conn.query_params["expand"] == "permissions"

        Req.Test.json(conn, %{
          "key" => "ds",
          "permissions" => %{
            "data" => [
              read_by(%{"type" => "group", "name" => "Mirror-Restricted"}),
              read_by(%{"type" => "user", "userKey" => "2c96bdmin", "username" => "bdmin"}),
              read_by(%{"type" => "anonymous"}),
              %{
                "operation" => %{"operationKey" => "administer"},
                "subject" => %{"type" => "user", "userKey" => "an-admin"}
              }
            ]
          }
        })
      end)

      assert {:ok, grants} = DcHttpSource.space_permissions("ds", [])

      assert grants == [
               %{operation: "read", subject_type: "group", subject_key: "mirror-restricted"},
               %{operation: "read", subject_type: "user", subject_key: "2c96bdmin"},
               %{operation: "read", subject_type: "user", subject_key: "bdmin"},
               %{operation: "read", subject_type: "anonymous", subject_key: nil}
             ]
    end

    test "fall back to the explicit resource when an older build cannot expand them" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/space/ds" ->
            Plug.Conn.send_resp(conn, 404, "")

          "/rest/api/space/ds/permissions" ->
            Req.Test.json(conn, [
              read_by(%{"type" => "group", "name" => "confluence-users"})
            ])
        end
      end)

      assert {:ok, [grant]} = DcHttpSource.space_permissions("ds", [])
      assert grant.subject_key == "confluence-users"
    end

    test "a credential that may not read permissions is reported, not read as open" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 403, ~s({"message":"not permitted"})) end)

      assert {:error, {:forbidden, _body}} = DcHttpSource.space_permissions("ds", [])
    end

    test "a circle of principals nobody identifies grants nothing" do
      assert DcHttpSource.parse_space_permissions(%{"permissions" => %{"data" => []}}) == []
      assert DcHttpSource.parse_space_permissions([]) == []
      assert DcHttpSource.parse_space_permissions(nil) == []

      assert DcHttpSource.parse_space_permissions([
               read_by(%{"type" => "group", "name" => "  "}),
               read_by(%{"type" => "user"}),
               read_by(%{"type" => "ghost"})
             ]) == []
    end
  end

  describe "groups" do
    test "are listed by name, because DC publishes no id" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/group"
        Req.Test.json(conn, %{"results" => [%{"type" => "group", "name" => "mirror-readers"}]})
      end)

      assert {:ok, [group]} = DcHttpSource.groups([])
      assert group.name == "mirror-readers"
      assert group.id == nil
    end

    test "are read by name, and their members carry what the site says" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/group/mirror-readers/member"

        Req.Test.json(conn, %{
          "results" => [
            %{
              "type" => "known",
              "username" => "bdmin",
              "userKey" => "2c96bdmin",
              "email" => "bdmin@example.com",
              "displayName" => "B Dmin"
            },
            %{"type" => "known", "username" => "nobody", "email" => ""}
          ],
          "_links" => %{}
        })
      end)

      {:ok, count} =
        DcHttpSource.each_group_member_page(%{name: "mirror-readers"}, [], &send(self(), &1))

      assert count == 2

      assert_received [
        %{account_id: "2c96bdmin", email: "bdmin@example.com", display_name: "B Dmin"}
      ]

      assert_received [%{account_id: nil, email: nil, display_name: nil}]
    end

    test "page through the absolute next link the site publishes" do
      stub(fn conn ->
        case conn.query_params["start"] do
          nil ->
            Req.Test.json(conn, %{
              "results" => [%{"username" => "one"}],
              "_links" => %{"next" => @base_url <> "/rest/api/group/g/member?start=1&limit=1"}
            })

          "1" ->
            Req.Test.json(conn, %{"results" => [%{"username" => "two"}], "_links" => %{}})
        end
      end)

      assert {:ok, 2} =
               DcHttpSource.each_group_member_page(%{name: "g"}, [], fn _page -> :ok end)
    end

    test "a group without a name cannot be asked about" do
      assert {:error, {:no_group_name, nil}} =
               DcHttpSource.each_group_member_page(%{name: nil}, [], fn _page -> :ok end)
    end
  end

  describe "people" do
    test "are read by username, with the status the site reports" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/user"
        assert conn.query_params["username"] == "bdmin"
        assert conn.query_params["expand"] == "status"

        Req.Test.json(conn, %{
          "type" => "known",
          "username" => "bdmin",
          "displayName" => "B Dmin",
          "email" => "bdmin@example.com",
          "status" => "current"
        })
      end)

      assert {:ok, %{account_status: "current", email: "bdmin@example.com"}} =
               DcHttpSource.user_status("bdmin", [])
    end

    test "carry the picture path DC publishes, fetched from the install itself" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/user" ->
            Req.Test.json(conn, %{
              "displayName" => "B Dmin",
              "profilePicture" => %{"path" => "/images/icons/profilepics/default.svg"}
            })

          "/images/icons/profilepics/default.svg" ->
            conn
            |> Plug.Conn.put_resp_content_type("image/svg+xml")
            |> Plug.Conn.send_resp(200, "<svg/>")
        end
      end)

      assert {:ok, %{display_name: "B Dmin", avatar: avatar}} = DcHttpSource.person("bdmin", [])
      assert avatar.media_type == "image/svg+xml"
      assert avatar.body == "<svg/>"
    end

    test "have no avatar when the site names no picture" do
      stub(fn conn -> Req.Test.json(conn, %{"displayName" => "B Dmin"}) end)

      assert {:ok, %{avatar: nil}} = DcHttpSource.person("bdmin", [])
    end

    test "answer with their groups by username" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/user/memberof"
        assert conn.query_params["username"] == "bdmin"
        Req.Test.json(conn, %{"results" => [%{"name" => "confluence-users"}, %{"name" => nil}]})
      end)

      assert {:ok, ["confluence-users"]} = DcHttpSource.groups_of_account("bdmin", [])
    end
  end

  describe "content" do
    test "a page names its space inline, or in the expandable link when it must" do
      stub(fn conn ->
        Req.Test.json(conn, %{
          "id" => "1002",
          "type" => "page",
          "title" => "Overview",
          "space" => %{"key" => "ds"},
          "body" => %{"storage" => %{"value" => "<p>hi</p>"}}
        })
      end)

      assert {:ok, page} = DcHttpSource.page(1002, [])
      assert page.space_key == "ds"
    end

    # The defect this pins: the parser is shared with the Cloud client, and it
    # used to build a record's address from *its own* module's base URL. A Data
    # Center mirror of `localhost:8090`, in a process whose environment still
    # named a Cloud site, stored `https://dled.atlassian.net/wiki/spaces/ds/…`
    # for every page — "View original" sent the reader to a site nobody was
    # mirroring, however many times the page was re-read.
    test "a page's address is the install that answered, not the other client's" do
      TestConfig.put(ConfluencePhxMirror.Confluence.HttpSource,
        base_url: "https://somewhere-else.atlassian.net"
      )

      stub(fn conn ->
        Req.Test.json(conn, %{
          "id" => "1002",
          "type" => "page",
          "title" => "Overview",
          "space" => %{"key" => "ds"},
          "body" => %{"storage" => %{"value" => "<p>hi</p>"}},
          "_links" => %{"webui" => "/spaces/ds/pages/1002/Overview"}
        })
      end)

      assert {:ok, page} = DcHttpSource.page(1002, [])

      assert page.url == "http://dc.example.test/spaces/ds/pages/1002/Overview"
    end

    # The install its own answer names wins over any guess: a Cloud site behind a
    # custom domain and a Data Center install behind a proxy both defeat a rule
    # about host names, and `_links.base` is the install's own statement of the
    # address its pages live at.
    test "a record's own base names the site its address is built on" do
      stub(fn conn ->
        Req.Test.json(conn, %{
          "id" => "1002",
          "type" => "page",
          "title" => "Overview",
          "space" => %{"key" => "ds"},
          "body" => %{"storage" => %{"value" => "<p>hi</p>"}},
          "_links" => %{
            "base" => "https://wiki.acme.com/wiki",
            "webui" => "/spaces/ds/pages/1002/Overview"
          }
        })
      end)

      assert {:ok, page} = DcHttpSource.page(1002, [])
      assert page.url == "https://wiki.acme.com/wiki/spaces/ds/pages/1002/Overview"
    end

    test "a count comes from the search total" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/content/search"
        Req.Test.json(conn, %{"totalSize" => 4, "results" => []})
      end)

      assert {:ok, %{page: 4, blogpost: 4}} = DcHttpSource.counts("ds", [])
    end

    test "an answer without a total is not read as zero" do
      stub(fn conn -> Req.Test.json(conn, %{"results" => []}) end)

      assert {:error, :no_total} = DcHttpSource.counts("ds", [])
    end
  end

  describe "a page's files" do
    # The install states when a file was last replaced, and the mirror keeps
    # that answer: a file's age is what decides whether it is read again.
    test "a file carries the time the install says it was uploaded" do
      stub(fn conn ->
        Req.Test.json(conn, %{
          "results" => [
            attachment_json(id: "att1", when: "2026-12-09T20:15:30.000Z"),
            attachment_json(id: "att2", when: "not a date at all")
          ]
        })
      end)

      assert {:ok, [readable, unreadable]} = DcHttpSource.attachments(1002, [])

      assert readable.updated_at == ~U[2026-12-09 20:15:30.000Z]

      # An answer the client cannot read is a file without an age, not a page
      # that fails: the file is still there, and its bytes are still worth
      # having.
      assert unreadable.updated_at == nil
      assert unreadable.filename == "diagram.svg"
    end
  end

  describe "bytes" do
    test "an attachment is downloaded from the install" do
      stub(fn conn ->
        assert conn.request_path == "/download/attachments/1/fixture.csv"
        Plug.Conn.send_resp(conn, 200, "a,b\n1,2\n")
      end)

      attachment = %{download_url: "/download/attachments/1/fixture.csv"}

      assert {:ok, "a,b\n1,2\n"} = DcHttpSource.attachment_data(attachment, [])
    end

    test "a redirect is followed only inside the install" do
      stub(fn conn ->
        case conn.request_path do
          "/download/attachments/1/moved.png" ->
            conn
            |> Plug.Conn.put_resp_header(
              "location",
              @base_url <> "/download/attachments/2/moved.png"
            )
            |> Plug.Conn.send_resp(302, "")

          "/download/attachments/2/moved.png" ->
            Plug.Conn.send_resp(conn, 200, "png-bytes")
        end
      end)

      attachment = %{download_url: "/download/attachments/1/moved.png"}

      assert {:ok, "png-bytes"} = DcHttpSource.attachment_data(attachment, [])
    end

    test "a redirect off the install is refused" do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://elsewhere.test/x.png")
        |> Plug.Conn.send_resp(302, "")
      end)

      attachment = %{download_url: "/download/attachments/1/away.png"}

      assert {:error, {:redirect_not_allowed, "http://elsewhere.test/x.png"}} =
               DcHttpSource.attachment_data(attachment, [])
    end

    test "an error status is reported with the code" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)

      attachment = %{download_url: "/download/attachments/1/gone.png"}

      assert {:error, {:http, 500}} = DcHttpSource.attachment_data(attachment, [])
    end

    # A file that redirects to itself is a loop, not a walk: the fourth answer
    # is the last one asked for.
    test "a redirect that comes back to itself is not followed forever" do
      {:ok, asked} = Agent.start_link(fn -> 0 end)

      stub(fn conn ->
        Agent.update(asked, &(&1 + 1))

        conn
        |> Plug.Conn.put_resp_header("location", @base_url <> conn.request_path)
        |> Plug.Conn.send_resp(302, "")
      end)

      attachment = %{download_url: "/download/attachments/1/loop.png"}

      assert {:error, {:http, 302}} = DcHttpSource.attachment_data(attachment, [])
      assert Agent.get(asked, & &1) == 4
    end

    test "a download the install never answers is a transport error" do
      stub(fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      attachment = %{download_url: "/download/attachments/1/lost.png"}

      assert {:error, {:transport, %Req.TransportError{reason: :econnrefused}}} =
               DcHttpSource.attachment_data(attachment, [])
    end

    # A page with fifteen images sends fifteen requests, and they were the one
    # part of the client that skipped the limiter: the read that found them was
    # politely paced and the fifteen that followed were not, which is the burst a
    # site answers with `429`.
    test "a download is paced like any other request" do
      limiter = ConfluencePhxMirror.Confluence.RateLimiter
      ConfluencePhxMirror.Confluence.Traffic.reset()

      on_exit(fn ->
        ConfluencePhxMirror.Confluence.Traffic.reset()
        limiter.configure(5, 5)
      end)

      # One token a go: the second download has to wait for the bucket.
      limiter.configure(2, 1)
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, "png-bytes") end)

      attachment = %{download_url: "/download/attachments/1/paced.png"}

      assert {:ok, "png-bytes"} = DcHttpSource.attachment_data(attachment, [])
      assert {:ok, "png-bytes"} = DcHttpSource.attachment_data(attachment, [])

      assert %{throttled: 1} = ConfluencePhxMirror.Confluence.Traffic.summary()
    end

    test "a throttled download waits and is tried again" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      stub(fn conn ->
        case Agent.get_and_update(counter, fn asked -> {asked, asked + 1} end) do
          0 ->
            conn
            |> Plug.Conn.put_resp_header("retry-after", "0")
            |> Plug.Conn.send_resp(429, "")

          _second ->
            Plug.Conn.send_resp(conn, 200, "png-bytes")
        end
      end)

      attachment = %{download_url: "/download/attachments/1/throttled.png"}

      assert {:ok, "png-bytes"} = DcHttpSource.attachment_data(attachment, [])
    end

    test "a space icon comes with the media type the site served" do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/png; charset=binary")
        |> Plug.Conn.send_resp(200, "png")
      end)

      assert {:ok, %{body: "png", media_type: "image/png"}} =
               DcHttpSource.space_icon(%{path: "/download/attachments/9/icon.png"}, [])
    end
  end

  describe "a request that fails" do
    test "is retried, and the retry may succeed" do
      stub(fn conn ->
        case Process.get(:calls, 0) do
          0 ->
            Process.put(:calls, 1)
            Plug.Conn.send_resp(conn, 503, "")

          _second ->
            Req.Test.json(conn, %{"results" => []})
        end
      end)

      assert {:ok, []} = DcHttpSource.spaces([])
    end

    test "a server error after the last attempt is reported" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 503, "try later") end)

      assert {:error, {:http, 503, "try later"}} = DcHttpSource.spaces([])
    end

    test "an unauthorized answer is reported at once, with the body for the operator" do
      put_config(retries: 5)

      stub(fn conn ->
        send(self(), :asked)
        Plug.Conn.send_resp(conn, 401, ~s({"message":"Basic Authentication has been disabled"}))
      end)

      assert {:error, {:unauthorized, body}} = DcHttpSource.spaces([])
      assert body =~ "Basic Authentication has been disabled"
      assert_received :asked
      refute_received :asked
    end

    test "a missing space is not_found, which the sync reads as a case to skip" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

      assert {:error, :not_found} = DcHttpSource.page(1002, [])
    end

    test "a transport error is retried and then reported as transport" do
      stub(fn conn -> Req.Test.transport_error(conn, :timeout) end)

      assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} =
               DcHttpSource.spaces([])
    end

    test "a body that is not JSON is not a page" do
      stub(fn conn -> Plug.Conn.send_resp(conn, 200, "<html>login</html>") end)

      assert {:error, :invalid_json} = DcHttpSource.spaces([])
    end

    # A `429` is the site telling the client to stop, so it is asked again as
    # often as a throttle is worth asking — not as often as a flaky server —
    # and then the number goes to the run, which comes back later.
    test "a site that keeps refusing with 429 is handed to the run, not retried forever" do
      on_exit(fn -> ConfluencePhxMirror.Confluence.RateLimiter.configure(5, 5) end)

      stub(fn conn ->
        send(self(), :asked)
        Plug.Conn.send_resp(conn, 429, "<html>Too Many Requests</html>")
      end)

      assert {:error, {:throttled, _seconds}} = DcHttpSource.spaces([])
      assert_received :asked
      assert_received :asked
      refute_received :asked
    end

    # The old client ignored the site's own number when it was large and asked
    # again a quarter of a second later, which is how one throttle became a
    # storm of them.
    test "a site that names a long wait is not asked again at all" do
      on_exit(fn -> ConfluencePhxMirror.Confluence.RateLimiter.configure(5, 5) end)

      stub(fn conn ->
        send(self(), :asked)

        conn
        |> Plug.Conn.put_resp_header("retry-after", "300")
        |> Plug.Conn.send_resp(429, "")
      end)

      assert {:error, {:throttled, 300}} = DcHttpSource.spaces([])
      assert_received :asked
      refute_received :asked
    end

    # Not every install answers with `Retry-After`: a rate-limiting proxy in
    # front of one publishes when it will be ready again instead, and that
    # number is just as good as the other.
    test "a proxy's reset header is read as the wait" do
      on_exit(fn -> ConfluencePhxMirror.Confluence.RateLimiter.configure(5, 5) end)
      ready_at = System.system_time(:second) + 240

      stub(fn conn ->
        send(self(), :asked)

        conn
        |> Plug.Conn.put_resp_header("x-ratelimit-reset", Integer.to_string(ready_at))
        |> Plug.Conn.send_resp(429, "")
      end)

      assert {:error, {:throttled, seconds}} = DcHttpSource.spaces([])
      assert seconds in 230..240
      assert_received :asked
      refute_received :asked
    end
  end

  describe "what changed, by owner" do
    test "is resolved from each result's container" do
      stub(fn conn ->
        assert conn.request_path == "/rest/api/content/search"

        Req.Test.json(conn, %{
          "results" => [
            %{
              "type" => "comment",
              "id" => "5001",
              "container" => %{"type" => "page", "id" => "77"}
            },
            %{
              "type" => "attachment",
              "id" => "5002",
              "container" => %{"type" => "blogpost", "id" => "78"}
            },
            %{
              "type" => "attachment",
              "id" => "5003",
              "container" => %{"type" => "global", "id" => "9"}
            }
          ]
        })
      end)

      assert {:ok, %{pages: pages, space_attachments: 1, comments: comments}} =
               DcHttpSource.touched_since(nil, [])

      assert Enum.sort(pages) == [77, 78]
      assert comments == %{"5001" => 77}
    end

    test "asks the site when a comment sits in a thread" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/content/search" ->
            Req.Test.json(conn, %{
              "results" => [
                %{
                  "type" => "attachment",
                  "id" => "5004",
                  "container" => %{"type" => "comment", "id" => "5009"}
                }
              ]
            })

          "/rest/api/content/5009" ->
            Req.Test.json(conn, %{"container" => %{"type" => "page", "id" => "79"}})
        end
      end)

      assert {:ok, %{pages: [79]}} = DcHttpSource.touched_since(nil, [])
    end

    test "refuses a container it cannot attribute" do
      stub(fn conn ->
        Req.Test.json(conn, %{
          "results" => [
            %{"type" => "attachment", "id" => "5005", "container" => %{"type" => "whiteboard"}}
          ]
        })
      end)

      assert {:error, {:unexpected_container, "whiteboard"}} =
               DcHttpSource.touched_since(nil, [])
    end

    # The thread's page is the one thing that makes a comment a page's change.
    # A site that answers with something else has left the run without an
    # owner, and that is said here rather than guessed at.
    test "a comment whose thread names no page refuses the run" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/content/search" ->
            Req.Test.json(conn, %{
              "results" => [
                %{
                  "type" => "attachment",
                  "id" => "5006",
                  "container" => %{"type" => "comment", "id" => "5010"}
                }
              ]
            })

          "/rest/api/content/5010" ->
            Req.Test.json(conn, %{"container" => %{"type" => "folder", "id" => "3"}})
        end
      end)

      assert {:error, {:comment_container, %{"type" => "folder", "id" => "3"}}} =
               DcHttpSource.touched_since(nil, [])
    end

    test "a thread the site cannot be asked about stops the run with that reason" do
      stub(fn conn ->
        case conn.request_path do
          "/rest/api/content/search" ->
            Req.Test.json(conn, %{
              "results" => [
                %{
                  "type" => "attachment",
                  "id" => "5007",
                  "container" => %{"type" => "comment", "id" => "5011"}
                }
              ]
            })

          "/rest/api/content/5011" ->
            Req.Test.transport_error(conn, :timeout)
        end
      end)

      assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} =
               DcHttpSource.touched_since(nil, [])
    end
  end

  defp read_by(subject) do
    %{"operation" => %{"operationKey" => "read", "targetType" => "space"}, "subject" => subject}
  end

  # The line the operator reads is the only place the site's own words arrive:
  # 1,340 "failed" in a summary, with nothing on the page saying what the site
  # said, is why the sync log grew this rule.
  test "a refusal is a line that carries the code and the site's words" do
    ConfluencePhxMirror.Sync.Log.clear()

    stub(fn conn ->
      conn
      |> Req.Test.json(%{"message" => "Please contact your administrator"})
      |> Map.put(:status, 500)
    end)

    assert {:error, {:http, 500, body}} = DcHttpSource.spaces([])
    assert body =~ "contact your administrator"

    # The attempt that ended the call is the error line; the one before it is
    # the retry's warning, and both name what the site said.
    last =
      ConfluencePhxMirror.Sync.Log.entries()
      |> Enum.filter(&(&1.message =~ " 500 "))
      |> List.last()

    assert last.level == :error
    assert last.message =~ "Please contact your administrator"
  end

  # The button promises that nothing is read from the site. A request sleeping
  # out a minute of backoff used to keep reading once it woke, which is what an
  # operator sees as "pause did nothing".
  test "a paused mirror stops instead of waiting out a retry" do
    TestConfig.put(:sync, paused: true)

    Req.Test.expect(__MODULE__, 1, fn conn ->
      conn |> Req.Test.json(%{"message" => "boom"}) |> Map.put(:status, 500)
    end)

    assert {:error, {:paused, sentence}} = DcHttpSource.spaces([])
    assert sentence =~ "stop reading"
  end

  defp header(conn, name) do
    conn.req_headers |> List.keyfind(name, 0) |> then(&(&1 && elem(&1, 1)))
  end
end
