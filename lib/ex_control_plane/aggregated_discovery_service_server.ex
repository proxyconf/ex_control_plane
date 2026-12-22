defmodule ExControlPlane.AggregatedDiscoveryServiceServer do
  @moduledoc false
  require Logger
  use GRPC.Server, service: Envoy.Service.Discovery.V3.AggregatedDiscoveryService.Service

  alias Envoy.Service.Discovery.V3.DiscoveryRequest
  alias Envoy.Config.Core.V3.Node

  # The xDS protocol only requires the node identifier on the first request of a
  # stream, subsequent requests may omit it. The node is therefore carried
  # through the request stream instead of being re-read from every request.
  def stream_aggregated_resources(request, stream) do
    Enum.reduce(request, nil, fn r, node_info ->
      handle_discovery_request(r, stream, node_info)
    end)

    :ok
  end

  defp handle_discovery_request(
         %DiscoveryRequest{
           version_info: version,
           response_nonce: nonce,
           error_detail: error,
           resource_names: _,
           type_url: type_url
         } = req,
         stream,
         previous_node_info
       ) do
    case node_info(req, previous_node_info) do
      {:ok, node_info} ->
        ensure_authorized!(node_info, previous_node_info, stream)

        if not is_nil(error) do
          Logger.error("ADS discovery request error #{inspect(error)}")
        end

        # `version_info` is opaque to the node and survives reconnects, it is
        # forwarded for logging only. The `response_nonce` decides whether this
        # is an initial request, an ACK, or a NACK.
        case ExControlPlane.Stream.event(stream, node_info, type_url, %{
               version_info: version,
               nonce: nonce,
               error: error
             }) do
          {:error, :max_children} ->
            # Dropping the request would leave the node without this resource
            # type until it happens to reconnect. Ending the session makes it
            # reconnect with backoff, possibly to another control plane instance.
            raise GRPC.RPCError,
              status: :resource_exhausted,
              message: "Stream limit reached, cannot serve #{type_url}"

          _ ->
            node_info
        end

      :error ->
        # Nothing identifies the node, so the request cannot be routed to a
        # cluster. Drop it instead of tearing down the stream.
        Logger.error(
          "ADS discovery request for #{inspect(type_url)} without node identification, ignoring"
        )

        previous_node_info
    end
  end

  defp handle_discovery_request(req, _stream, previous_node_info) do
    Logger.error("Unexpected ADS request #{inspect(req)}, ignoring")
    previous_node_info
  end

  # Checked whenever the identity changes, so a node cannot pass the check for one
  # cluster and then name another on the same stream.
  defp ensure_authorized!(node_info, node_info, _stream), do: :ok

  defp ensure_authorized!(node_info, _previous_node_info, stream) do
    case ExControlPlane.NodeAuthorizer.authorizer_mod().authorize(node_info, stream) do
      :ok ->
        :ok

      {:error, reason} ->
        :telemetry.execute(
          [:ex_control_plane, :node, :rejected],
          %{count: 1},
          Map.put(node_info, :reason, reason)
        )

        Logger.warning(
          "ADS node #{inspect(node_info.node_id)} rejected for cluster " <>
            "#{inspect(node_info.cluster)}: #{inspect(reason)}"
        )

        raise GRPC.RPCError,
          status: :permission_denied,
          message: "Node is not allowed to receive this cluster's configuration"
    end
  end

  defp node_info(%DiscoveryRequest{node: %Node{id: node_id, cluster: cluster}}, _previous) do
    {:ok, %{cluster: cluster, node_id: node_id}}
  end

  defp node_info(%DiscoveryRequest{}, nil), do: :error
  defp node_info(%DiscoveryRequest{}, previous), do: {:ok, previous}
end
