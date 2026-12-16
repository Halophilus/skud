defmodule Skud.Hardware.HeaterGPIOTest do
  use ExUnit.Case, async: true

  alias Skud.Hardware.HeaterGPIO
  alias Skud.TestSupport.Hardware.RecordingGPIO

  setup do
    state =
      start_supervised!(
        {Agent,
         fn -> %{operations: [], open_results: [], write_results: [], close_results: []} end}
      )

    Process.put({RecordingGPIO, :state}, state)
    %{state: state}
  end

  test "active-high output opens inactive and maps commands to physical values", %{state: state} do
    assert {:ok, handle} = open(1)
    assert :ok = HeaterGPIO.set_heater(handle, :on)
    assert :ok = HeaterGPIO.set_heater(handle, :off)
    assert :ok = HeaterGPIO.close(handle)

    assert operations(state) == [
             {:open, "GPIO17", :output, [initial_value: 0, on_busy: :error]},
             {:write, 1},
             {:write, 0},
             {:write, 0},
             :close
           ]
  end

  test "active-low output opens high and closes high", %{state: state} do
    assert {:ok, handle} = open(0)
    assert :ok = HeaterGPIO.set_heater(handle, :on)
    assert :ok = HeaterGPIO.close(handle)

    assert operations(state) == [
             {:open, "GPIO17", :output, [initial_value: 1, on_busy: :error]},
             {:write, 0},
             {:write, 1},
             :close
           ]
  end

  test "busy or missing GPIOs return the error without writes or forced takeover", %{state: state} do
    for reason <- [:already_open, :not_found] do
      Agent.update(state, &%{&1 | open_results: [{:error, reason}], operations: []})
      assert {:error, ^reason} = open(1)
      assert [{:open, _, :output, [initial_value: 0, on_busy: :error]}] = operations(state)
    end
  end

  test "write errors and exceptions reach the caller; an OFF attempt can follow", %{state: state} do
    {:ok, handle} = open(1)

    Agent.update(state, fn data ->
      %{data | write_results: [{:error, :eio}, {:raise, %ErlangError{original: :eio}}]}
    end)

    assert {:error, :eio} = HeaterGPIO.set_heater(handle, :on)

    assert {:error, {:gpio_exception, :write, %ErlangError{original: :eio}}} =
             HeaterGPIO.set_heater(handle, :off)

    assert :ok = HeaterGPIO.set_heater(handle, :off)
    assert :ok = HeaterGPIO.close(handle)
  end

  test "backend exits are returned as failures", %{state: state} do
    {:ok, handle} = open(1)
    Agent.update(state, &%{&1 | write_results: [{:exit, :driver_down}]})

    assert {:error, {:gpio_failure, :write, :exit, :driver_down}} =
             HeaterGPIO.set_heater(handle, :on)

    assert :ok = HeaterGPIO.close(handle)
  end

  test "close releases the line even when the OFF write fails", %{state: state} do
    {:ok, handle} = open(1)
    Agent.update(state, &%{&1 | write_results: [{:error, :eio}]})

    assert {:error, {:off_failed, :eio}} = HeaterGPIO.close(handle)
    assert [:close, {:write, 0} | _rest] = Enum.reverse(operations(state))
  end

  test "close reports release failures and preserves both failure reasons", %{state: state} do
    {:ok, handle} = open(1)
    Agent.update(state, &%{&1 | close_results: [{:error, :ebadf}]})
    assert {:error, {:close_failed, :ebadf}} = HeaterGPIO.close(handle)

    Agent.update(state, fn data ->
      %{data | write_results: [{:error, :eio}], close_results: [{:error, :ebadf}]}
    end)

    assert {:error, {:off_and_close_failed, :eio, :ebadf}} = HeaterGPIO.close(handle)
  end

  test "invalid options and commands perform no GPIO operations", %{state: state} do
    for options <- [
          nil,
          %{},
          %{pin: "GPIO17"},
          %{pin: -1, active_value: 1},
          %{pin: "", active_value: 1},
          %{pin: {"gpiochip0", -1}, active_value: 1},
          %{pin: [17, 18], active_value: 1},
          %{pin: 17, active_value: true},
          %{pin: 17, active_value: 2},
          %{pin: 17, active_value: 1, gpio_module: nil}
        ] do
      assert {:error, :invalid_options} = HeaterGPIO.open(options)
    end

    assert operations(state) == []
    {:ok, handle} = open(1)
    before = operations(state)
    assert {:error, :invalid_command} = HeaterGPIO.set_heater(handle, true)
    assert operations(state) == before
    assert :ok = HeaterGPIO.close(handle)
  end

  test "a missing GPIO module is rejected without attempting an open", %{state: state} do
    assert {:error, :gpio_unavailable} =
             HeaterGPIO.open(%{pin: "GPIO17", active_value: 1, gpio_module: String})

    assert operations(state) == []
  end

  test "accepts explicit label, controller/offset, controller/label, or legacy index", %{
    state: state
  } do
    for pin <- ["GPIO17", {"gpiochip0", 17}, {"gpiochip0", "GPIO17"}, 17] do
      assert {:ok, handle} =
               HeaterGPIO.open(%{pin: pin, active_value: 1, gpio_module: RecordingGPIO})

      assert :ok = HeaterGPIO.close(handle)
    end

    assert Enum.count(operations(state), &match?({:open, _, _, _}, &1)) == 4
  end

  defp open(active_value),
    do: HeaterGPIO.open(%{pin: "GPIO17", active_value: active_value, gpio_module: RecordingGPIO})

  defp operations(state), do: Agent.get(state, & &1.operations)
end
