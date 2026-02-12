defmodule Playwright.Artifact do
  @moduledoc false
  use Playwright.SDK.ChannelOwner

  @property :absolute_path

  @doc """
  Saves the artifact to the given path.
  """
  @spec save_as(t(), binary()) :: :ok | {:error, term()}
  def save_as(%__MODULE__{session: session, guid: guid}, path) do
    Channel.post(session, {:guid, guid}, :save_as, %{path: path})
  end

  @doc """
  Reads the artifact content as a binary stream and returns it.
  """
  @spec read_content(t()) :: {:ok, binary()} | {:error, term()}
  def read_content(%__MODULE__{session: session, guid: guid}) do
    case Channel.post(session, {:guid, guid}, :stream) do
      %{stream: %{guid: stream_guid}} ->
        read_stream(session, stream_guid)

      {:error, _} = error ->
        error

      _ ->
        {:error, :stream_not_available}
    end
  end

  defp read_stream(session, stream_guid) do
    read_stream_chunks(session, stream_guid, [])
  end

  defp read_stream_chunks(session, stream_guid, acc) do
    case Channel.post(session, {:guid, stream_guid}, :read, %{size: 65536}) do
      {:ok, %{binary: data}} when data != "" ->
        read_stream_chunks(session, stream_guid, [Base.decode64!(data) | acc])

      _ ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
    end
  end
end
