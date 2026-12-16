defmodule Skud.Current.AcquisitionTest do
  use ExUnit.Case, async: true

  alias Skud.Current.Acquisition
  alias Skud.TestSupport.Current.{ControlledAdapter, ScriptedAdapter}

  test "publishes consecutive complete windows in conversion order" do
    pid = start_source(readings: [-32_768, 0, 32_767, 12, 12, -1])

    assert_receive {:current_window, ^pid, {:ok, [-32_768, 0, 32_767]}, first}, 1000
    assert_receive {:current_window, ^pid, {:ok, [12, 12, -1]}, second}, 1000

    for timing <- [first, second] do
      assert timing.sample_count == 3
      assert timing.duration_ms >= 0
      assert timing.duration_ms == timing.responded_at_ms - timing.window_started_at_ms
    end
  end

  test "supports a one-sample window" do
    pid = start_source(readings: [123], samples_per_window: 1)
    assert_receive {:current_window, ^pid, {:ok, [123]}, %{sample_count: 1}}, 1000
  end

  test "discards a partial window after a read error and recovers with new samples" do
    pid =
      start_source(
        readings: [1, {:error, :conversion_timeout}, 2, 3],
        samples_per_window: 2,
        retry_interval_ms: 5
      )

    assert_receive {:current_window, ^pid, {:error, :conversion_timeout}, failed}, 1000
    assert failed.sample_count == 1
    assert_receive {:current_window, ^pid, {:ok, [2, 3]}, %{sample_count: 2}}, 1000
    refute_receive {:current_window, ^pid, {:ok, [1, 2]}, _}, 20
  end

  test "does not publish an exhausted partial script as a valid window" do
    pid = start_source(readings: [1], samples_per_window: 2)

    assert_receive {:current_window, ^pid, {:error, :script_exhausted}, %{sample_count: 1}}, 1000
    refute_receive {:current_window, ^pid, {:ok, _}, _}, 20

    state = Acquisition.status(pid)
    assert state.samples_rev == []
    assert state.sample_count == 0
    assert state.last_error == :script_exhausted
    assert Process.alive?(pid)
  end

  test "rejects invalid raw results instead of publishing them" do
    pid = start_controlled(samples_per_window: 1)
    assert_receive {:current_read_requested, ^pid, request}, 1000
    send(pid, {:current_read_result, request, {:ok, 32_768}})

    assert_receive {:current_window, ^pid, {:error, {:invalid_read_result, {:ok, 32_768}}}, _},
                   1000
  end

  test "rejects a final conversion that returns after the window deadline" do
    pid = start_controlled(samples_per_window: 1, max_window_duration_ms: 10)
    assert_receive {:current_read_requested, ^pid, request}, 1000

    # Cross the real deadline while the adapter call is deliberately in progress.
    Process.sleep(20)
    send(pid, {:current_read_result, request, {:ok, 123}})

    assert_receive {:current_window, ^pid, {:error, :window_timeout}, timing}, 1000
    assert timing.duration_ms > 10
    assert timing.sample_count == 0
    refute_receive {:current_window, ^pid, {:ok, _}, _}, 20
    assert Process.alive?(pid)
  end

  test "ignores sample and timeout messages from a different window" do
    pid = start_source(readings: [], retry_interval_ms: 1000)
    assert_receive {:current_window, ^pid, {:error, :script_exhausted}, _}, 1000

    state = Acquisition.status(pid)
    stale_token = make_ref()
    send(pid, {:sample, stale_token})
    send(pid, {:window_timeout, stale_token})

    assert Acquisition.status(pid) == state
    refute_receive {:current_window, ^pid, _, _}, 20
  end

  test "opening retries stop at the configured budget without terminating" do
    pid =
      start_controlled(
        adapter_options: %{test_pid: self(), open_error: :disconnected},
        retry_interval_ms: 5
      )

    assert_receive {:current_open_attempt, ^pid}, 1000
    assert_receive {:current_open_attempt, ^pid}, 1000
    assert_receive {:current_open_attempt, ^pid}, 1000
    refute_receive {:current_open_attempt, ^pid}, 30

    state = Acquisition.status(pid)
    assert state.status == :unavailable
    assert state.attempts == 3
    assert state.last_error == :disconnected
    assert Process.alive?(pid)

    send(pid, :retry_open)
    send(pid, :begin_window)
    assert Acquisition.status(pid) == state
    refute_receive {:current_open_attempt, ^pid}, 20
  end

  test "shutdown closes the source process" do
    pid = start_source(readings: [])
    assert_receive {:current_window, ^pid, {:error, :script_exhausted}, _}, 1000
    source = Acquisition.status(pid).handle
    assert Process.alive?(source)

    assert stop_supervised(Acquisition) == :ok
    refute Process.alive?(source)
  end

  test "rejects invalid window and retry settings" do
    for option <- [
          :samples_per_window,
          :max_window_duration_ms,
          :max_attempts,
          :retry_interval_ms
        ],
        value <- [nil, 0, -1, 1.5] do
      opts = Keyword.put(base_options(), option, value)

      assert {:error, {:invalid_options, _child_spec}} =
               start_supervised({Acquisition, Keyword.put(opts, :name, nil)}, id: {option, value})
    end
  end

  test "requires window size and duration configuration" do
    for option <- [:samples_per_window, :max_window_duration_ms] do
      opts = Keyword.delete(base_options(), option)

      assert {:error, {:invalid_options, _child_spec}} =
               start_supervised({Acquisition, Keyword.put(opts, :name, nil)}, id: option)
    end
  end

  defp start_source(opts) do
    {readings, opts} = Keyword.pop!(opts, :readings)

    opts =
      base_options()
      |> Keyword.put(:adapter_options, %{readings: readings})
      |> Keyword.merge(opts)

    start_supervised!({Acquisition, Keyword.put(opts, :name, nil)})
  end

  defp start_controlled(opts) do
    opts =
      base_options()
      |> Keyword.put(:adapter, ControlledAdapter)
      |> Keyword.put(:adapter_options, %{test_pid: self()})
      |> Keyword.merge(opts)

    start_supervised!({Acquisition, Keyword.put(opts, :name, nil)})
  end

  defp base_options do
    [
      adapter: ScriptedAdapter,
      adapter_options: %{},
      consumer: self(),
      samples_per_window: 3,
      max_window_duration_ms: 5000,
      max_attempts: 3,
      retry_interval_ms: 1000
    ]
  end
end
