defmodule Manza.Test.SseStubServer do
  @moduledoc """
  A local HTTP server for the listen stream tests, mirroring manza-ruby's
  `spec/support/sse_stub_server.rb`. The cassettes cannot hold a server-sent
  event stream, and Bypass cannot hang up without answering, so these tests
  talk to a raw socket. Each connection runs the next script, a function that
  writes the response to the socket; the connection closes when the script
  returns (a dropped stream). Requests are recorded as `%{path: path, headers:
  %{lowercase name => value}}`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @stream_header "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"

  defstruct [:port, :acceptor, :requests]

  @doc "The status line and headers that open an event stream."
  def stream_header, do: @stream_header

  @doc "A script that opens an event stream, writes each part, then drops the connection."
  def stream(parts) do
    fn socket ->
      :ok = :gen_tcp.send(socket, @stream_header)
      Enum.each(parts, &:gen_tcp.send(socket, &1))
    end
  end

  @doc "A script that answers with a status and a JSON body."
  def status(code, opts \\ []) do
    payload = if opts[:body], do: Jason.encode!(opts[:body]), else: ""

    lines =
      [
        "HTTP/1.1 #{code} Status",
        "Content-Type: application/json",
        "Content-Length: #{byte_size(payload)}",
        "Connection: close"
      ] ++ Enum.map(Keyword.get(opts, :headers, []), fn {name, value} -> "#{name}: #{value}" end)

    fn socket -> :gen_tcp.send(socket, Enum.join(lines, "\r\n") <> "\r\n\r\n" <> payload) end
  end

  @doc "One server-sent event frame; `data` is JSON-encoded unless it is a string."
  def frame(opts) do
    data = if is_binary(opts[:data]), do: opts[:data], else: Jason.encode!(opts[:data])

    lines =
      if(opts[:id], do: ["id: #{opts[:id]}"], else: []) ++
        ["event: #{opts[:event]}", "data: #{data}"]

    Enum.join(lines, "\n") <> "\n\n"
  end

  @doc "Starts a server running one script per connection; stopped when the test exits."
  def start(scripts) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    {:ok, requests} = Agent.start(fn -> [] end)
    acceptor = spawn(fn -> serve(listen, scripts, requests) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      if Process.alive?(requests), do: Agent.stop(requests)
    end)

    %__MODULE__{port: port, acceptor: acceptor, requests: requests}
  end

  def base_url(%__MODULE__{port: port}), do: "http://127.0.0.1:#{port}"

  @doc "The requests served so far, oldest first."
  def requests(%__MODULE__{requests: requests}), do: Agent.get(requests, &Enum.reverse/1)

  defp serve(listen, scripts, requests) do
    Enum.each(scripts, fn script ->
      {:ok, socket} = :gen_tcp.accept(listen)
      request = read_request(socket)
      Agent.update(requests, &[request | &1])
      script.(socket)
      :gen_tcp.close(socket)
    end)

    # The listen socket closes with this process when the test exits.
    Process.sleep(:infinity)
  end

  defp read_request(socket) do
    :ok = :inet.setopts(socket, packet: :line)
    {:ok, request_line} = :gen_tcp.recv(socket, 0, 5_000)
    [_method, path | _rest] = String.split(request_line, " ")
    headers = read_headers(socket, %{})
    :ok = :inet.setopts(socket, packet: :raw)
    %{path: path, headers: headers}
  end

  defp read_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, "\r\n"} ->
        acc

      {:ok, line} ->
        [name, value] = String.split(line, ":", parts: 2)
        read_headers(socket, Map.put(acc, String.downcase(String.trim(name)), String.trim(value)))
    end
  end
end
