defmodule Skud.Current.ScriptedAdapterTest do
  use ExUnit.Case, async: true

  alias Skud.TestSupport.Current.ScriptedAdapter

  test "returns signed codes in order, including separate equal readings" do
    readings = [-32_768, -1, 0, 0, 32_767]

    with_source(readings, fn source ->
      for code <- readings do
        assert ScriptedAdapter.read(source) == {:ok, code}
      end
    end)
  end

  test "consumes a scripted error and permits subsequent recovery" do
    with_source([123, {:error, :conversion_timeout}, -456], fn source ->
      assert ScriptedAdapter.read(source) == {:ok, 123}
      assert ScriptedAdapter.read(source) == {:error, :conversion_timeout}
      assert ScriptedAdapter.read(source) == {:ok, -456}
    end)
  end

  test "exhaustion never replays the last valid conversion" do
    with_source([123], fn source ->
      assert ScriptedAdapter.read(source) == {:ok, 123}
      assert ScriptedAdapter.read(source) == {:error, :script_exhausted}
      assert ScriptedAdapter.read(source) == {:error, :script_exhausted}
    end)
  end

  test "an empty source immediately reports exhaustion" do
    with_source([], fn source ->
      assert ScriptedAdapter.read(source) == {:error, :script_exhausted}
    end)
  end

  test "rejects missing scripts, invalid entries, and out-of-range codes" do
    invalid_options = [
      %{},
      %{readings: nil},
      %{readings: [32_768]},
      %{readings: [-32_769]},
      %{readings: [1.0]},
      %{readings: ["123"]},
      %{readings: [{:ok, 123}]}
    ]

    for options <- invalid_options do
      assert ScriptedAdapter.open(options) == {:error, :invalid_script}
    end
  end

  test "sources retain independent positions in their scripts" do
    with_source([1, 2], fn first ->
      with_source([3, 4], fn second ->
        assert ScriptedAdapter.read(first) == {:ok, 1}
        assert ScriptedAdapter.read(second) == {:ok, 3}
        assert ScriptedAdapter.read(first) == {:ok, 2}
        assert ScriptedAdapter.read(second) == {:ok, 4}
      end)
    end)
  end

  test "closing a source terminates its state process" do
    {:ok, source} = ScriptedAdapter.open(%{readings: [123]})

    assert Process.alive?(source)
    assert ScriptedAdapter.close(source) == :ok
    refute Process.alive?(source)
  end

  defp with_source(readings, test) do
    {:ok, source} = ScriptedAdapter.open(%{readings: readings})

    try do
      test.(source)
    after
      ScriptedAdapter.close(source)
    end
  end
end
