defmodule Skud.Temperature.AcquisitionTest do
  alias Skud.Temperature.Acquisition
  alias Skud.TestSupport.Temperature.FixedAdapter
  alias Skud.TestSupport.Temperature.FailingAdapter
  use ExUnit.Case, async: true

  test "becomes ready when the adapter opens successfully" do
    pid = start_supervised!({Acquisition, name: nil, adapter: FixedAdapter, consumer: self()})

    assert_receive {:temperature_read, ^pid, {:ok, 25.0}, timing}, 100
    assert is_integer(timing.read_started_at_ms)
    assert is_integer(timing.responded_at_ms)
    assert is_integer(timing.duration_ms)
    assert timing.duration_ms >= 0
    assert timing.duration_ms == timing.responded_at_ms - timing.read_started_at_ms

    state = :sys.get_state(pid)

    assert state.status == :ready
    refute is_nil(state.handle)
    assert is_nil(state.last_error)
    assert Process.alive?(pid)
  end

  test "stops automatic opening after max attempts" do
    test_pid = self()

    start_opts = [
      adapter: FailingAdapter,
      consumer: test_pid,
      adapter_options: %{test_pid: test_pid},
      max_attempts: 3,
      retry_interval_ms: 10
    ]

    {:ok, pid} =
      start_supervised({Acquisition, Keyword.put(start_opts, :name, nil)})

    assert_receive :open_attempted, 100
    assert_receive :open_attempted, 100
    assert_receive :open_attempted, 100
    refute_receive :open_attempted, 100

    assert Process.alive?(pid)

    state = :sys.get_state(pid)
    assert state.status == :unavailable
    assert state.last_error == :sensor_unavailable
    assert state.attempts == 3
    assert state.handle == nil
  end
end
