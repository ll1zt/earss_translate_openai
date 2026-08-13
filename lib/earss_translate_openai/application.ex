defmodule EarssTranslateOpenai.Application do
  @moduledoc false

  use Application

  @register_attempts 30
  @register_interval_ms 200

  @impl true
  def start(_type, _args) do
    _ = maybe_register()
    # Host may start after this app; retry until registered or the budget is
    # spent. Stops as soon as registration succeeds (or is already done).
    _ = schedule_register_retries()

    children = []
    opts = [strategy: :one_for_one, name: EarssTranslateOpenai.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Short-lived helper process (bounded retries, exits on success): it is not
  # part of the supervision tree on purpose — once registration succeeds or
  # the attempt budget is spent there is nothing left to supervise.
  defp schedule_register_retries do
    spawn(fn ->
      Enum.reduce_while(1..@register_attempts, :ok, fn _attempt, _acc ->
        Process.sleep(@register_interval_ms)

        case maybe_register() do
          :ok -> {:halt, :ok}
          :already -> {:halt, :ok}
          :waiting -> {:cont, :ok}
          _ -> {:cont, :ok}
        end
      end)
    end)
  end

  # Host Earss exposes Earss.Enrichment.Registry (enricher registry). When
  # running this package alone (mix test), the module is absent — skip
  # registration quietly.
  defp maybe_register do
    registry = Module.concat([Earss, Enrichment, Registry])

    if Process.whereis(registry) &&
         Code.ensure_loaded?(registry) &&
         function_exported?(registry, :register, 1) do
      case apply(registry, :register, [
             %{
               id: EarssTranslateOpenai.Translator.id(),
               module: EarssTranslateOpenai.Translator,
               version: "0.1.0"
             }
           ]) do
        :ok -> :ok
        {:error, :already_registered} -> :already
        other -> other
      end
    else
      :waiting
    end
  rescue
    _ -> :waiting
  catch
    :exit, _ -> :waiting
  end
end
