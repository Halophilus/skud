defmodule Skud.Current.MeasurementTest do
  use ExUnit.Case, async: true

  alias Skud.Current.Measurement

  test "samples at the calibrated offset produce zero current" do
    calibration = %{zero_offset_code: 2000, amps_per_code: 0.01}
    {:ok, measurement} = Measurement.measure([2000, 2000, 2000, 2000], calibration)

    assert measurement.rms_codes == 0.0
    assert measurement.current_rms_a == 0.0
  end

  test "calculates RMS for an ideal sine wave sampled at quarter-cycle intervals" do
    raw_codes = [0, 1000, 0, -1000]
    calibration = %{zero_offset_code: 0, amps_per_code: 0.01}
    {:ok, measurement} = Measurement.measure(raw_codes, calibration)

    assert_in_delta measurement.rms_codes, 1000 / :math.sqrt(2), 0.000001
    assert_in_delta measurement.current_rms_a, 10 / :math.sqrt(2), 0.000001
    assert measurement.raw_codes == raw_codes
    assert measurement.sample_count == 4
    assert measurement.calibration == calibration
  end

  test "removes a configured bias before calculating RMS" do
    {:ok, unbiased} =
      Measurement.measure([0, 1000, 0, -1000], %{zero_offset_code: 0, amps_per_code: 0.01})

    {:ok, biased} =
      Measurement.measure([2000, 3000, 2000, 1000], %{
        zero_offset_code: 2000,
        amps_per_code: 0.01
      })

    assert_in_delta biased.current_rms_a, unbiased.current_rms_a, 0.000001
  end

  test "uses the supplied zero offset instead of removing the window mean" do
    {:ok, measurement} =
      Measurement.measure([50, 50], %{zero_offset_code: 0, amps_per_code: 0.1})

    assert measurement.rms_codes == 50.0
    assert measurement.current_rms_a == 5.0
  end

  test "supports fractional zero offsets" do
    {:ok, measurement} =
      Measurement.measure([10, 11], %{zero_offset_code: 10.5, amps_per_code: 2})

    assert measurement.rms_codes == 0.5
    assert measurement.current_rms_a == 1.0
  end

  test "changing scale changes current without changing raw data or RMS codes" do
    raw_codes = [-100, 100]
    {:ok, first} = Measurement.measure(raw_codes, %{zero_offset_code: 0, amps_per_code: 0.01})
    {:ok, second} = Measurement.measure(raw_codes, %{zero_offset_code: 0, amps_per_code: 0.02})

    assert second.raw_codes == first.raw_codes
    assert second.rms_codes == first.rms_codes
    assert_in_delta second.current_rms_a, first.current_rms_a * 2, 0.000001
  end

  test "rejects an empty window instead of treating it as zero current" do
    assert Measurement.measure([], %{zero_offset_code: 0, amps_per_code: 0.01}) ==
             {:error, :empty_window}
  end

  test "rejects invalid samples and containers" do
    for raw_codes <- [nil, 123, [1.0], [32_768], [-32_769], [0, :bad], [{:error, :timeout}]] do
      assert Measurement.measure(raw_codes, %{zero_offset_code: 0, amps_per_code: 0.01}) ==
               {:error, :invalid_raw_codes}
    end
  end

  test "requires explicit valid offset and scale" do
    for calibration <- [
          nil,
          %{},
          %{zero_offset_code: 0},
          %{amps_per_code: 0.01},
          %{zero_offset_code: nil, amps_per_code: 0.01},
          %{zero_offset_code: 32_768, amps_per_code: 0.01},
          %{zero_offset_code: -32_769, amps_per_code: 0.01},
          %{zero_offset_code: 0, amps_per_code: 0},
          %{zero_offset_code: 0, amps_per_code: -1},
          %{zero_offset_code: 0, amps_per_code: :unknown}
        ] do
      assert Measurement.measure([0, 1], calibration) == {:error, :invalid_calibration}
    end
  end

  test "reports numeric overflow instead of returning a current value" do
    assert Measurement.measure([100], %{zero_offset_code: 0, amps_per_code: 1.0e308}) ==
             {:error, :numeric_overflow}
  end
end
