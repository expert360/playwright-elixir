defmodule Playwright.Download do
  @moduledoc false
  use Playwright.SDK.ChannelOwner

  @property :artifact
  @property :suggested_filename
  @property :url

  @spec path(t()) :: binary() | nil
  def path(%__MODULE__{} = download) do
    case artifact(download) do
      %Playwright.Artifact{absolute_path: path} when is_binary(path) -> path
      _ -> nil
    end
  end
end
