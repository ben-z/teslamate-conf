# The single Recreate logger runs this after migrations, before it starts
# collecting data. Every open session belongs to a previous process.
defmodule RecoverSessions do
  import Ecto.Query
  require Logger
  alias TeslaMate.{Log, Repo}
  alias TeslaMate.Log.{Charge, ChargingProcess, Drive, Position}

  def run(repo) do
    for schema <- [Drive, ChargingProcess],
        id <- repo.all(from(s in schema, where: is_nil(s.end_date), order_by: s.id, select: s.id)) do
      label = "#{inspect(schema)} ##{id}"
      session = from(s in schema, where: s.id == ^id and is_nil(s.end_date), lock: "FOR UPDATE")

      case repo.transaction(fn -> finish(repo.one!(session)) end) do
        {:ok, :closed} -> Logger.info("Recovered interrupted #{label}")
        {:error, {:review, reason}} -> Logger.warning("Left #{label} open for review: #{reason}")
      end
    end
  end

  defp finish(%Drive{id: id} = drive) do
    bounds = sample_bounds(from(p in Position, where: p.drive_id == ^id))
    {:ok, saved} = Log.close_drive(drive, lookup_address: false)

    # TeslaMate deletes very short drives and unlinks their positions.
    if Ecto.get_meta(saved, :state) == :deleted or not is_number(saved.distance) do
      review("insufficient position or odometer data")
    end

    verify_bounds(saved, bounds)
  end

  defp finish(%ChargingProcess{id: id} = charge) do
    if not is_nil(charge.cost), do: review("recorded cost")
    bounds = sample_bounds(from(c in Charge, where: c.charging_process_id == ^id))
    {:ok, saved} = Log.complete_charging_process(charge)
    if is_nil(saved.charge_energy_added), do: review("inconsistent energy readings")
    verify_bounds(saved, bounds)
  end

  # Use TeslaMate's 15-minute driving timeout as a conservative boundary.
  # A gap can hide a separate trip or charging session.
  defp sample_bounds(samples) do
    times = from(s in samples, select: %{at: s.date, prev: lag(s.date) |> over(order_by: s.date)})

    {first, last, gap} =
      Repo.one(
        from(s in subquery(times),
          select:
            {min(s.at), max(s.at),
             fragment("bool_or(? - ? >= interval '15 minutes')", s.at, s.prev)}
        )
      )

    if first == last, do: review("fewer than two distinct sample times")
    if gap, do: review("gap between samples")
    {first, last}
  end

  defp verify_bounds(%{start_date: first, end_date: last}, {first, last}), do: :closed
  defp verify_bounds(_, _), do: raise("Session boundaries differ from recorded samples")

  defp review(reason), do: Repo.rollback({:review, reason})
end

if is_nil(Application.get_env(:teslamate, :import_directory)) do
  {:ok, _, _} = Ecto.Migrator.with_repo(TeslaMate.Repo, &RecoverSessions.run/1)
end
