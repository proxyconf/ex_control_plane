defmodule ExControlPlane.NodeAuthorizer.AllowAll do
  @moduledoc """
  The default authorizer: every node may receive the cluster it asks for.
  """
  @behaviour ExControlPlane.NodeAuthorizer

  @impl true
  def authorize(_node_info, _grpc_stream), do: :ok
end
