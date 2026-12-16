defmodule Skud.Hardware.GPIOOutputTest do
  use ExUnit.Case, async: false

  alias Skud.Hardware.GPIOOutput
  alias Skud.TestSupport.Hardware.GPIOBank

  setup do
    start_supervised!({GPIOBank, self()})
    %{heater: %{pin: "GPIO5", active_value: 1, gpio_module: GPIOBank}}
  end

  test "without a heartbeat line, OFF works and ON is refused before a write", context do
    assert {:ok, handle} = GPIOOutput.open(%{heater: context.heater})
    assert GPIOOutput.inhibit_reasons(handle) == [:heartbeat_not_configured]
    assert :ok = GPIOOutput.set_heater(handle, :off)
    before = GPIOBank.operations()
    assert {:error, :heartbeat_not_configured} = GPIOOutput.set_heater(handle, :on)
    assert {:error, :heartbeat_not_configured} = GPIOOutput.heartbeat(handle)
    assert GPIOBank.operations() == before
    assert :ok = GPIOOutput.close(handle)
  end

  test "configured heartbeat permits commands and emits a finite inactive-ending pulse",
       context do
    {:ok, handle} = open_with_heartbeat(context.heater)
    assert GPIOOutput.inhibit_reasons(handle) == []
    assert :ok = GPIOOutput.set_heater(handle, :on)
    assert :ok = GPIOOutput.heartbeat(handle)

    assert_receive {:gpio_event, {:open, "GPIO5", :output, opts}, :ok, _}
    assert opts[:initial_value] == 0
    assert_receive {:gpio_event, {:open, "GPIO25", :output, opts}, :ok, _}
    assert opts[:initial_value] == 0
    assert_receive {:gpio_event, {:write, "GPIO5", 1}, :ok, _}
    assert_receive {:gpio_event, {:write, "GPIO25", 1}, :ok, started}
    assert_receive {:gpio_event, {:write, "GPIO25", 0}, :ok, finished}
    assert finished - started >= 10

    assert :ok = GPIOOutput.close(handle)
    assert_receive {:gpio_event, {:write, "GPIO5", 0}, :ok, _}
    assert_receive {:gpio_event, {:close, "GPIO5"}, :ok, _}
    assert_receive {:gpio_event, {:write, "GPIO25", 0}, :ok, _}
    assert_receive {:gpio_event, {:close, "GPIO25"}, :ok, _}
  end

  test "heartbeat write failure still attempts to restore inactive", context do
    {:ok, handle} = open_with_heartbeat(context.heater)
    GPIOBank.fail_next("GPIO25", :write, {:error, :eio})
    assert {:error, :eio} = GPIOOutput.heartbeat(handle)
    assert_receive {:gpio_event, {:write, "GPIO25", 1}, {:error, :eio}, _}
    assert_receive {:gpio_event, {:write, "GPIO25", 0}, :ok, _}
    assert :ok = GPIOOutput.close(handle)
  end

  test "inactive-ending pulse failure is reported", context do
    {:ok, handle} = open_with_heartbeat(context.heater)
    GPIOBank.fail_next("GPIO25", :write, :ok)
    GPIOBank.fail_next("GPIO25", :write, {:error, :eio})
    assert {:error, :eio} = GPIOOutput.heartbeat(handle)
    assert :ok = GPIOOutput.close(handle)
  end

  test "a heartbeat open failure closes the previously opened heater", context do
    GPIOBank.fail_next("GPIO25", :open, {:error, :already_open})
    assert {:error, :already_open} = open_with_heartbeat(context.heater)
    assert_receive {:gpio_event, {:write, "GPIO5", 0}, :ok, _}
    assert_receive {:gpio_event, {:close, "GPIO5"}, :ok, _}
  end

  test "invalid pulse durations and repeated pins are rejected before GPIO access", context do
    for width <- [0, -1, 1001, 1.5, nil] do
      assert {:error, :invalid_options} = open_with_heartbeat(context.heater, width)
    end

    assert {:error, :invalid_options} =
             GPIOOutput.open(%{
               heater: context.heater,
               heartbeat: Map.put(context.heater, :pulse_width_ms, 10)
             })

    assert GPIOBank.operations() == []
  end

  defp open_with_heartbeat(heater, width \\ 10) do
    GPIOOutput.open(%{
      heater: heater,
      heartbeat: %{pin: "GPIO25", active_value: 1, pulse_width_ms: width, gpio_module: GPIOBank}
    })
  end
end
