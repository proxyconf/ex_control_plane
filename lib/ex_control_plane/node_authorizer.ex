defmodule ExControlPlane.NodeAuthorizer do
  @moduledoc """
  Decides whether a node may receive the configuration of the cluster it names.

  A node chooses its cluster in `node.cluster` of its discovery requests. Without
  a check, any node that can open an ADS stream can ask for any cluster's
  configuration. An authorizer ties the requested cluster to something the node
  cannot pick freely, typically its TLS client certificate:

      config :ex_control_plane, node_authorizer_mod: MyApp.NodeAuthorizer

  The authorizer runs when a stream first names its node, and again whenever a
  request names a different node or cluster. On `{:error, reason}` the stream
  ends with `PERMISSION_DENIED` and `[:ex_control_plane, :node, :rejected]` is
  emitted. An authorizer that raises also ends the stream, so errors fail closed.

  The default, `ExControlPlane.NodeAuthorizer.AllowAll`, accepts every node.
  """

  @type node_info :: %{cluster: String.t(), node_id: String.t()}

  @callback authorize(node_info(), grpc_stream :: GRPC.Server.Stream.t()) ::
              :ok | {:error, reason :: term()}

  @doc """
  The DER-encoded client certificate of the stream's TLS connection, or `:error`
  if the client presented none.
  """
  @spec peer_certificate(GRPC.Server.Stream.t()) :: {:ok, binary()} | :error
  def peer_certificate(%{adapter: adapter, payload: payload}) do
    case adapter.get_cert(payload) do
      cert when is_binary(cert) -> {:ok, cert}
      _ -> :error
    end
  end

  @doc false
  def authorizer_mod do
    Application.get_env(:ex_control_plane, :node_authorizer_mod, __MODULE__.AllowAll)
  end
end
