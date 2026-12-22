defmodule ExControlPlane.NodeAuthorizerTest do
  use ExUnit.Case, async: false

  alias ExControlPlane.AggregatedDiscoveryServiceServer
  alias ExControlPlane.NodeAuthorizer
  alias Envoy.Service.Discovery.V3.DiscoveryRequest
  alias Envoy.Config.Core.V3.Node

  @moduletag capture_log: true

  @cluster_type "type.googleapis.com/envoy.config.cluster.v3.Cluster"
  @listener_type "type.googleapis.com/envoy.config.listener.v3.Listener"
  @cert "fake-der-certificate"

  defmodule FakeCodec do
    def encode(msg), do: msg
  end

  defmodule FakeAdapter do
    def send_reply(_payload, _data, _opts), do: :ok
    def get_cert(%{cert: cert}), do: cert
  end

  # Allows a node only if the certificate it presented names its cluster, and
  # reports every call to the test process.
  defmodule CertMatchesCluster do
    @behaviour ExControlPlane.NodeAuthorizer

    @impl true
    def authorize(node_info, grpc_stream) do
      send(:node_authorizer_test, {:authorize, node_info})

      case NodeAuthorizer.peer_certificate(grpc_stream) do
        {:ok, "cert-for:" <> cluster} when cluster == node_info.cluster -> :ok
        {:ok, _other} -> {:error, :cluster_not_in_certificate}
        :error -> {:error, :no_certificate}
      end
    end
  end

  defmodule Crashing do
    @behaviour ExControlPlane.NodeAuthorizer

    @impl true
    def authorize(_node_info, _grpc_stream), do: raise("authorizer bug")
  end

  setup do
    Process.register(self(), :node_authorizer_test)

    on_exit(fn ->
      Application.delete_env(:ex_control_plane, :node_authorizer_mod)
    end)

    :ok
  end

  defp start_control_plane(authorizer) do
    if authorizer, do: Application.put_env(:ex_control_plane, :node_authorizer_mod, authorizer)
    {:ok, apps} = Application.ensure_all_started(:ex_control_plane)

    on_exit(fn ->
      apps
      |> Enum.reverse()
      |> Enum.each(fn app ->
        Application.stop(app)
        Application.unload(app)
      end)
    end)
  end

  defp request(opts) do
    %DiscoveryRequest{
      version_info: "",
      response_nonce: "",
      node: Keyword.get(opts, :node, envoy_node("cluster-a")),
      type_url: Keyword.get(opts, :type_url, @cluster_type),
      resource_names: []
    }
  end

  defp envoy_node(cluster), do: %Node{id: "node-1", cluster: cluster}

  defp grpc_stream(cert) do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

    %{
      codec: FakeCodec,
      adapter: FakeAdapter,
      access_mode: :normal,
      payload: %{pid: agent, cert: cert}
    }
  end

  defp served?(grpc_stream, cluster, type_url) do
    Registry.lookup(ExControlPlane.StreamRegistry, {grpc_stream, cluster, type_url}) != []
  end

  describe "default authorizer" do
    test "serves any node, with or without a client certificate" do
      start_control_plane(nil)
      stream = grpc_stream(:undefined)

      assert :ok =
               AggregatedDiscoveryServiceServer.stream_aggregated_resources(
                 [request(node: envoy_node("any-cluster"))],
                 stream
               )

      assert served?(stream, "any-cluster", @cluster_type)
    end

    test "never reads the stream, so it works with streams that cannot report a certificate" do
      start_control_plane(nil)
      {:ok, agent} = Agent.start_link(fn -> [] end)

      assert :ok =
               AggregatedDiscoveryServiceServer.stream_aggregated_resources([request([])], agent)
    end
  end

  describe "custom authorizer" do
    test "serves a node whose certificate allows its cluster" do
      start_control_plane(CertMatchesCluster)
      stream = grpc_stream("cert-for:cluster-a")

      assert :ok =
               AggregatedDiscoveryServiceServer.stream_aggregated_resources(
                 [request([])],
                 stream
               )

      assert served?(stream, "cluster-a", @cluster_type)
      assert_received {:authorize, %{cluster: "cluster-a", node_id: "node-1"}}
    end

    test "ends the stream with PERMISSION_DENIED when the cluster is not allowed" do
      start_control_plane(CertMatchesCluster)
      stream = grpc_stream("cert-for:cluster-a")

      error =
        assert_raise GRPC.RPCError, fn ->
          AggregatedDiscoveryServiceServer.stream_aggregated_resources(
            [request(node: envoy_node("cluster-b"))],
            stream
          )
        end

      assert error.status == GRPC.Status.permission_denied()
      refute served?(stream, "cluster-b", @cluster_type)
    end

    test "denies a node without a client certificate" do
      start_control_plane(CertMatchesCluster)
      stream = grpc_stream(:undefined)

      assert_raise GRPC.RPCError, fn ->
        AggregatedDiscoveryServiceServer.stream_aggregated_resources([request([])], stream)
      end

      refute served?(stream, "cluster-a", @cluster_type)
    end

    test "checks again when a node switches to another cluster on the same stream" do
      start_control_plane(CertMatchesCluster)
      stream = grpc_stream("cert-for:cluster-a")

      assert_raise GRPC.RPCError, fn ->
        AggregatedDiscoveryServiceServer.stream_aggregated_resources(
          [request([]), request(node: envoy_node("cluster-b"), type_url: @listener_type)],
          stream
        )
      end

      assert served?(stream, "cluster-a", @cluster_type)
      refute served?(stream, "cluster-b", @listener_type)
    end

    test "does not check again for requests that omit or repeat the node" do
      start_control_plane(CertMatchesCluster)
      stream = grpc_stream("cert-for:cluster-a")

      assert :ok =
               AggregatedDiscoveryServiceServer.stream_aggregated_resources(
                 [
                   request([]),
                   request(node: nil, type_url: @listener_type),
                   request(type_url: @listener_type)
                 ],
                 stream
               )

      assert_received {:authorize, _}
      refute_received {:authorize, _}
      assert served?(stream, "cluster-a", @listener_type)
    end

    test "a crashing authorizer ends the stream instead of serving the node" do
      start_control_plane(Crashing)
      stream = grpc_stream("cert-for:cluster-a")

      assert_raise RuntimeError, "authorizer bug", fn ->
        AggregatedDiscoveryServiceServer.stream_aggregated_resources([request([])], stream)
      end

      refute served?(stream, "cluster-a", @cluster_type)
    end

    test "emits a telemetry event for a rejected node" do
      start_control_plane(CertMatchesCluster)
      test_pid = self()
      handler = "node-rejected-#{inspect(test_pid)}"

      :telemetry.attach(
        handler,
        [:ex_control_plane, :node, :rejected],
        fn event, measurements, metadata, _ ->
          send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert_raise GRPC.RPCError, fn ->
        AggregatedDiscoveryServiceServer.stream_aggregated_resources(
          [request(node: envoy_node("cluster-b"))],
          grpc_stream("cert-for:cluster-a")
        )
      end

      assert_received {[:ex_control_plane, :node, :rejected], %{count: 1},
                       %{
                         cluster: "cluster-b",
                         node_id: "node-1",
                         reason: :cluster_not_in_certificate
                       }}
    end
  end

  describe "peer_certificate/1" do
    test "returns the DER certificate the client presented" do
      assert {:ok, @cert} = NodeAuthorizer.peer_certificate(grpc_stream(@cert))
    end

    test "returns :error without a client certificate" do
      assert :error = NodeAuthorizer.peer_certificate(grpc_stream(:undefined))
    end
  end
end
