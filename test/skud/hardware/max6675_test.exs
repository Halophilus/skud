defmodule Skud.Hardware.MAX6675Test do
  use ExUnit.Case, async: true

  alias Skud.Hardware.MAX6675
  alias Skud.Temperature.Acquisition
  alias Skud.TestSupport.Hardware.RecordingSPI

  test "decodes known wire frames including quarter-degree resolution and full scale" do
    for {frame, temperature} <- [
          {<<0x00, 0x00>>, 0.0},
          {<<0x00, 0x08>>, 0.25},
          {<<0x03, 0x20>>, 25.0},
          {<<0x0C, 0x80>>, 100.0},
          {<<0x7F, 0xF8>>, 1023.75}
        ] do
      assert {:ok, ^temperature} = MAX6675.decode(frame)
    end
  end

  test "ignores the undriven final bit" do
    assert {:ok, 25.0} = MAX6675.decode(<<0x03, 0x21>>)
    assert {:ok, 1023.75} = MAX6675.decode(<<0x7F, 0xF9>>)
  end

  test "an open thermocouple cannot return its temperature field as a valid reading" do
    assert {:error, :open_circuit} = MAX6675.decode(<<0x03, 0x24>>)
    assert {:error, :open_circuit} = MAX6675.decode(<<0x03, 0x25>>)
  end

  test "rejects invalid fixed bits, floating-high input, and invalid frame sizes" do
    for frame <- [
          <<0x83, 0x20>>,
          <<0x03, 0x22>>,
          <<0xFF, 0xFF>>,
          <<>>,
          <<0x03>>,
          <<0x03, 0x20, 0>>,
          <<0::15>>,
          nil,
          [0x03, 0x20]
        ] do
      assert {:error, :invalid_frame} = MAX6675.decode(frame)
    end
  end

  test "opens an explicitly selected bus with fixed framing and configurable speed" do
    {:ok, handle} = MAX6675.open(%{bus: "test-spi.0", spi_module: RecordingSPI})
    state = Agent.get(handle.bus, & &1)
    assert state.bus_name == "test-spi.0"
    assert state.options == [mode: 0, bits_per_word: 8, lsb_first: false, speed_hz: 500_000]
    :ok = MAX6675.close(handle)
    refute Process.alive?(handle.bus)

    {:ok, faster} =
      MAX6675.open(%{bus: "test-spi.1", spi_module: RecordingSPI, speed_hz: 1_000_000})

    assert Agent.get(faster.bus, & &1.options[:speed_hz]) == 1_000_000
    :ok = MAX6675.close(faster)
  end

  test "waits for conversion before the first and subsequent complete transfers" do
    {:ok, handle} = MAX6675.open(%{bus: "test-spi.0", spi_module: RecordingSPI})
    Agent.update(handle.bus, &%{&1 | results: [{:ok, <<0x03, 0x20>>}, {:ok, <<0x0C, 0x80>>}]})
    started = System.monotonic_time(:millisecond)
    assert {:ok, 25.0} = MAX6675.read(handle)
    assert {:ok, 100.0} = MAX6675.read(handle)
    transfers = Agent.get(handle.bus, & &1.transfers)
    assert [first, second] = transfers
    assert first.bytes == <<0, 0>>
    assert second.bytes == <<0, 0>>
    assert first.at_ms - started >= 250
    assert second.at_ms - first.at_ms >= 250
    :ok = MAX6675.close(handle)
  end

  test "propagates transfer failure without returning a cached temperature" do
    {:ok, handle} = MAX6675.open(%{bus: "test-spi.0", spi_module: RecordingSPI})
    Agent.update(handle.bus, &%{&1 | results: [{:error, :eio}]})
    assert {:error, :eio} = MAX6675.read(handle)
    :ok = MAX6675.close(handle)
  end

  test "propagates a bus-open error for acquisition's existing retry policy" do
    assert {:error, :enoent} = MAX6675.open(%{bus: "missing-spi", spi_module: RecordingSPI})
  end

  test "invalid bus and clock settings are rejected before opening SPI" do
    for options <- [
          nil,
          %{},
          %{bus: ""},
          %{bus: :not_a_bus},
          %{bus: "test", speed_hz: 0},
          %{bus: "test", speed_hz: 4_300_001},
          %{bus: "test", speed_hz: 1.5},
          %{bus: "test", spi_module: nil}
        ] do
      assert {:error, :invalid_options} = MAX6675.open(options)
    end

    assert {:error, :spi_unavailable} = MAX6675.open(%{bus: "test", spi_module: String})
  end

  test "acquisition publishes decoded readings and explicitly closes its SPI resource" do
    acquisition =
      start_supervised!(
        {Acquisition,
         name: nil,
         adapter: MAX6675,
         adapter_options: %{bus: "test-spi.0", spi_module: RecordingSPI},
         consumer: self(),
         sample_interval_ms: 60_000}
      )

    assert_receive {:temperature_read, ^acquisition, {:ok, 25.0}, timing}, 1500
    assert timing.duration_ms >= 250
    bus = :sys.get_state(acquisition).handle.bus

    Agent.update(bus, &%{&1 | results: [{:ok, <<0x03, 0x24>>}]})
    send(acquisition, :sample)
    assert_receive {:temperature_read, ^acquisition, {:error, :open_circuit}, _timing}, 1500
    state = :sys.get_state(acquisition)
    assert state.last_temperature == 25.0
    assert state.last_error == :open_circuit

    :ok = stop_supervised(Acquisition)
    refute Process.alive?(bus)
  end
end
