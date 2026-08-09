defmodule Mix.Tasks.Flux.Client do
  @shortdoc "Run the FluxNet terminal (connect to a station over KISS)"
  @moduledoc """
  Interactive FluxNet terminal — a modern flextalk / console TNC.

      mix flux.client --mycall N0CALL-1 --call DB0ABC --host 127.0.0.1 --port 8001
      mix flux.client --config station.toml --call DB0ABC
      mix flux.client --mycall N0CALL-1 --call DB0ABC --serial /dev/ttyUSB0 --speed 9600 --monitor

  Options:
    * `--config`  path to a TOML station config (see `FluxCore.Config`); CLI flags override it
    * `--mycall`  your callsign (default N0CALL)
    * `--call`    the station to connect to
    * `--host`    KISS-over-TCP host (default 127.0.0.1 — e.g. Direwolf)
    * `--port`    KISS-over-TCP port (default 8001)
    * `--serial`  serial device (e.g. /dev/ttyUSB0); overrides host/port
    * `--speed`   serial baud (default 9600)
    * `--monitor` print all heard frames

  Then type `/connect` to call, type lines to send, `/quit` to exit.
  """
  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    # Start the OTP apps (flux_core/flux_channel and their deps, incl. the NIF).
    Mix.Task.run("app.start")

    {opts, _rest, _invalid} =
      OptionParser.parse(argv,
        strict: [
          config: :string,
          mycall: :string,
          call: :string,
          host: :string,
          port: :integer,
          serial: :string,
          speed: :integer,
          monitor: :boolean
        ]
      )

    FluxClient.CLI.main(opts)
  end
end
