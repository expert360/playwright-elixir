defmodule Playwright do
  @moduledoc """
  `Playwright` launches and manages with Playwright browser-server instances.

  An example of using `Playwright` to drive automation:

  ## Example

      alias Playwright.API.{Browser, Page, Response}

      {:ok, browser}  = Playwright.launch(:chromium)
      {:ok, page}     = Browser.new_page(browser)
      {:ok, response} = Page.goto(browser, "http://example.com")

      assert Response.ok(response)

      Browser.close(browser)
  """

  use Playwright.SDK.ChannelOwner
  alias Playwright.SDK.Config

  @property :chromium
  @property :firefox
  @property :webkit

  @typedoc "The web client type used for `launch` and `connect` functions."
  @type client :: :chromium | :firefox | :webkit

  #   @typedoc "Options for `connect`."
  #   @type connect_options :: Playwright.SDK.Config.connect_options()
  #
  #   @typedoc "Options for `launch`."
  #   @type launch_options :: Playwright.SDK.Config.launch_options()

  @doc """
  Initiates an instance of `Playwright.Browser` use the WebSocket transport.

  Note that this approach assumes the a Playwright Server is running and
  handling WebSocket requests at the configured `ws_endpoint`.

  ## Returns

    - `{:ok, Playwright.Browser.t()}`

  ## Arguments

  | key/name  | typ   |             | description |
  | ----------| ----- | ----------- | ----------- |
  | `client`  | param | `client()`  | The type of client (browser) to launch. |
  | `options` | param | `options()` | `Playwright.SDK.Config.connect_options()` |
  """
  @spec launch(client(), Config.connect_options() | map()) :: {:ok, Playwright.Browser.t()}
  def connect(client, options \\ %{}) do
    options = Map.merge(Config.connect_options(), options)
    {:ok, session} = new_session(Playwright.SDK.Transport.WebSocket, options)
    {:ok, browser} = new_browser(session, client, options)
    {:ok, browser}
  end

  @doc """
  Initiates an instance of `Playwright.Browser` use the Driver transport.

  ## Returns

    - `{:ok, Playwright.Browser.t()}`

  ## Arguments

  | key/name  | typ   |             | description |
  | ----------| ----- | ----------- | ----------- |
  | `client`  | param | `client()`  | The type of client (browser) to launch. |
  | `options` | param | `options()` | `Playwright.SDK.Config.launch_options()` |
  """
  @spec launch(client(), Config.launch_options() | map()) ::
          {:ok, Playwright.Browser.t()} | {:error, term()}
  def launch(client, options \\ %{}) do
    options = Map.merge(Config.launch_options(), options)
    {:ok, session} = new_session(Playwright.SDK.Transport.Driver, options)

    # Capture the driver os_pid now, while the session chain is freshly up and
    # responsive — before the (possibly hanging) browser launch. This lets the
    # failure path reap by pid without re-walking a wedged GenServer chain.
    os_pid = Playwright.SDK.Channel.Session.os_pid(session)

    case new_browser(session, client, options) do
      {:ok, %Playwright.Browser{} = browser} ->
        {:ok, browser}

      {:ok, {:error, reason}} ->
        # Launch failed (commonly a driver timeout). The session and its OS
        # node+Chromium were already started by `new_session` — terminate and
        # reap them here so they do not orphan and exhaust local resources.
        close(session, os_pid)
        {:error, reason}

      other ->
        close(session, os_pid)
        {:error, {:unexpected_launch_result, other}}
    end
  end

  @doc """
  Tears down a launched browser (or an orphaned session) completely.

  Best-effort graceful `Browser.close`, then terminates the session GenServer and
  reaps the spawned OS process tree (node driver + Chromium). Safe to call on a
  browser, a session pid, or after a failed launch — always returns `:ok`.

  Erlang `{:spawn, _}` ports do not kill the external process when the port
  closes, so the explicit OS reap is required to prevent orphan accumulation.
  """
  @spec close(Playwright.Browser.t() | pid(), non_neg_integer() | nil) :: :ok
  def close(browser_or_session, os_pid_hint \\ nil)

  def close(%Playwright.Browser{session: session} = browser, os_pid_hint) do
    # Resolve os_pid BEFORE teardown (the session chain must still be alive to
    # walk it). Prefer a caller-supplied hint so cleanup still reaps when the
    # session GenServer has already died (e.g. a crashed BEAM path).
    os_pid = os_pid_hint || Playwright.SDK.Channel.Session.os_pid(session)
    graceful_close(browser)
    terminate_session(session)
    reap_os_process(os_pid)
    :ok
  end

  def close(session, os_pid_hint) when is_pid(session) do
    os_pid = os_pid_hint || Playwright.SDK.Channel.Session.os_pid(session)
    terminate_session(session)
    reap_os_process(os_pid)
    :ok
  end

  def close(_, _), do: :ok

  @doc """
  Returns the OS pid of the node+Chromium process backing a browser, or nil.
  """
  @spec os_pid(Playwright.Browser.t() | pid()) :: non_neg_integer() | nil
  def os_pid(%Playwright.Browser{session: session}),
    do: Playwright.SDK.Channel.Session.os_pid(session)

  def os_pid(session) when is_pid(session),
    do: Playwright.SDK.Channel.Session.os_pid(session)

  def os_pid(_), do: nil

  # private
  # ----------------------------------------------------------------------------

  # Bound graceful close so a wedged driver port can't block teardown.
  defp graceful_close(browser) do
    task = Task.async(fn -> safe_browser_close(browser) end)

    case Task.yield(task, 2_000) do
      {:ok, _} -> :ok
      _ -> Task.shutdown(task, :brutal_kill)
    end

    :ok
  end

  defp safe_browser_close(browser) do
    Playwright.Browser.close(browser)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp terminate_session(session) do
    case DynamicSupervisor.terminate_child(
           Playwright.SDK.Channel.Session.Supervisor,
           session
         ) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  # Forcefully reaps the whole driver subtree (node → Chromium → renderers).
  # `graceful_close/1` already gave the browser its chance to exit cleanly, so
  # this is the backstop: collect every descendant recursively and KILL leaves
  # first, then the root. `pkill -P` only covers direct children, so renderers
  # (grandchildren of node) would survive — hence the recursive walk.
  defp reap_os_process(nil), do: :ok

  defp reap_os_process(os_pid) when is_integer(os_pid) do
    (descendant_pids(os_pid) ++ [os_pid])
    |> Enum.each(&kill_pid/1)

    :ok
  end

  defp reap_os_process(_), do: :ok

  # Depth-first descendants, deepest last in the list so the caller kills leaves
  # before their parents.
  defp descendant_pids(pid) do
    children =
      case System.cmd("pgrep", ["-P", Integer.to_string(pid)], stderr_to_stdout: true) do
        {out, 0} -> out |> String.split() |> Enum.flat_map(&parse_pid/1)
        _ -> []
      end

    Enum.flat_map(children, &descendant_pids/1) ++ children
  rescue
    _ -> []
  end

  defp parse_pid(str) do
    case Integer.parse(String.trim(str)) do
      {pid, _} -> [pid]
      _ -> []
    end
  end

  defp kill_pid(pid) do
    System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    :ok
  rescue
    _ -> :ok
  end

  defp new_browser(session, client, options)
       when is_atom(client) and client in [:chromium, :firefox, :webkit] do
    with play <- Playwright.SDK.Channel.find(session, {:guid, "Playwright"}),
         guid <- Map.get(play, client)[:guid] do
      {:ok, Playwright.SDK.Channel.post(session, {:guid, guid}, :launch, options)}
    end
  end

  defp new_session(transport, args) do
    DynamicSupervisor.start_child(
      Playwright.SDK.Channel.Session.Supervisor,
      {Playwright.SDK.Channel.Session, {transport, args}}
    )
  end
end
