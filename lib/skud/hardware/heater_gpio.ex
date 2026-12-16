defmodule Skud.Hardware.HeaterGPIO do
  @moduledoc """
  Controls one heater-driver GPIO through Circuits.GPIO.

  Require an explicit `pin` and `active_value` (0 or 1). Set the inactive value
  in the initial output request. Do not take over busy GPIOs. `gpio_module`
  defaults to Circuits.GPIO and can be replaced for host tests.

  This is the heater-line driver, not the complete Skud.Output.Adapter. It
  does not provide heartbeat pulses, own retry policy, or verify heater current.
  The caller owns the handle and serializes commands.

  On close, attempt OFF and release the GPIO even if the write fails. Return
  failures to the caller. Inactive initialization and cleanup do not guarantee
  the electrical state before opening, after release, or during power loss.
  The external driver circuit must define its inactive state in those cases.
  """

  @type handle :: Skud.Hardware.DigitalOutput.handle()

  defdelegate open(options), to: Skud.Hardware.DigitalOutput
  defdelegate set_heater(handle, command), to: Skud.Hardware.DigitalOutput, as: :set
  defdelegate close(handle), to: Skud.Hardware.DigitalOutput
end
