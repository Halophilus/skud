defmodule Skud.Current.Measurement do
  @moduledoc """
  Calculates RMS current from a raw ADC window and explicit calibration.

  `zero_offset_code` is the calibrated zero-current ADC code. Fractional offsets
  are permitted. `amps_per_code` is the positive scale from centered ADC codes
  to primary current in amperes. This scale depends on the ADC configuration,
  CT ratio, and signal-conditioning circuit. No hardware defaults are supplied.

  Subtract the offset, square each centered sample, average the squares, then
  take the square root and apply the scale. Do not estimate offset from the
  window mean. Preserve raw codes and calibration in the result.

  The caller must validate window timing and sampling coverage. This calculation
  does not establish sensor health or permission to heat.
  """

  alias Skud.Current.Adapter

  @type calibration() :: %{
          zero_offset_code: number(),
          amps_per_code: number()
        }

  @type measurement() :: %{
          raw_codes: nonempty_list(Adapter.raw_code()),
          sample_count: pos_integer(),
          rms_codes: float(),
          current_rms_a: float(),
          calibration: calibration()
        }

  @spec measure([Adapter.raw_code()], calibration()) ::
          {:ok, measurement()}
          | {:error,
             :empty_window | :invalid_raw_codes | :invalid_calibration | :numeric_overflow}
  def measure(raw_codes, calibration) do
    cond do
      raw_codes == [] ->
        {:error, :empty_window}

      not valid_codes?(raw_codes) ->
        {:error, :invalid_raw_codes}

      not valid_calibration?(calibration) ->
        {:error, :invalid_calibration}

      true ->
        calculate(raw_codes, calibration)
    end
  end

  defp calculate(raw_codes, calibration) do
    %{zero_offset_code: offset, amps_per_code: scale} = calibration

    {sum_squares, count} =
      Enum.reduce(raw_codes, {0.0, 0}, fn code, {sum, count} ->
        centered = code - offset
        {sum + centered * centered, count + 1}
      end)

    rms_codes = :math.sqrt(sum_squares / count)

    {:ok,
     %{
       raw_codes: raw_codes,
       sample_count: count,
       rms_codes: rms_codes,
       current_rms_a: rms_codes * scale,
       calibration: %{zero_offset_code: offset, amps_per_code: scale}
     }}
  rescue
    ArithmeticError -> {:error, :numeric_overflow}
  end

  defp valid_codes?(codes) when is_list(codes) do
    Enum.all?(codes, fn code ->
      is_integer(code) and code >= -32_768 and code <= 32_767
    end)
  end

  defp valid_codes?(_codes), do: false

  @doc "Checks that calibration contains a supported offset and a positive current scale."
  @spec valid_calibration?(term()) :: boolean()
  def valid_calibration?(%{zero_offset_code: offset, amps_per_code: scale}) do
    is_number(offset) and offset >= -32_768 and offset <= 32_767 and
      is_number(scale) and scale > 0
  end

  def valid_calibration?(_calibration), do: false
end
