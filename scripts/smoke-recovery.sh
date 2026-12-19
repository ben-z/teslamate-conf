#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

image_for() {
  python3 -c 'import sys,yaml; print(yaml.safe_load(open("docker-compose.yml"))["services"][sys.argv[1]]["image"])' "$1"
}

logger_image="$(image_for teslamate)"
db="$(docker run --rm -d --network none --tmpfs /var/lib/postgresql/data \
  -e POSTGRES_DB=teslamate -e POSTGRES_PASSWORD=fixture "$(image_for database)" \
  -c listen_addresses=127.0.0.1)"
trap 'docker stop "${db:?}" >/dev/null' EXIT

run_release() {
  docker run --rm --network "container:$db" --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_HOST=127.0.0.1 -e DATABASE_USER=postgres -e DATABASE_PASS=fixture \
    -e DATABASE_NAME=teslamate -e MQTT_HOST=127.0.0.1 -e ENCRYPTION_KEY=fixture \
    -v "$PWD/deploy/recover.exs:/etc/teslamate/recover.exs:ro" "$logger_image" "$@"
}

sql() {
  docker exec -i "$db" psql -XqAt -v ON_ERROR_STOP=1 -U postgres -d teslamate "$@"
}

# The image entrypoint waits for PostgreSQL and applies the upstream migrations.
run_release true
sql <<'SQL'
INSERT INTO car_settings (id) VALUES (1);
INSERT INTO cars (id, eid, vid, vin, inserted_at, updated_at, settings_id)
VALUES (1, 1, 1, 'fixture', now(), now(), 1);

INSERT INTO drives (id, car_id, start_date)
SELECT id, 1, '2026-01-01' FROM generate_series(1, 3) id;
INSERT INTO positions (id, car_id, drive_id, date, latitude, longitude, odometer, ideal_battery_range_km)
VALUES (1, 1, 1, '2026-01-01 00:00', 0, 0, 10, 100),
       (2, 1, 1, '2026-01-01 00:02', 0, 0, 12, 98),
       (3, 1, 2, '2026-01-01 00:00', 0, 0, 10, 100),
       (4, 1, 2, '2026-01-01 00:01', 0, 0, 10, 100),
       (5, 1, 3, '2026-01-01 00:00', 0, 0, 10, 100),
       (6, 1, 3, '2026-01-01 00:15', 0, 0, 15, 90);

INSERT INTO charging_processes (id, car_id, position_id, start_date, cost)
VALUES (1, 1, 2, '2026-01-01', NULL), (2, 1, 2, '2026-01-01', NULL),
       (3, 1, 2, '2026-01-01', 7), (4, 1, 2, '2026-01-01', NULL);
INSERT INTO charges (charging_process_id, date, charge_energy_added, charger_power, ideal_battery_range_km)
VALUES (1, '2026-01-01 00:03', 1, 60, 100), (1, '2026-01-01 00:05', 3, 60, 110),
       (3, '2026-01-01 00:06', 0, 60, 110), (3, '2026-01-01 00:08', 2, 60, 120),
       (4, '2026-01-01 00:09', 3, 60, 120), (4, '2026-01-01 00:11', 1, 60, 130);
SQL

verify_recovery() {
  run_release bin/teslamate eval 'Code.eval_file("/etc/teslamate/recover.exs")'
  sql <<'SQL'
DO $$
BEGIN
  ASSERT EXISTS (SELECT FROM drives WHERE id = 1 AND end_date = '2026-01-01 00:02'
                 AND distance = 2 AND start_position_id = 1 AND end_position_id = 2);
  ASSERT (SELECT count(*) FROM drives WHERE end_date IS NULL) = 2;
  ASSERT (SELECT count(*) FROM positions WHERE drive_id = 2) = 2;
  ASSERT EXISTS (SELECT FROM charging_processes WHERE id = 1 AND end_date = '2026-01-01 00:05'
                 AND charge_energy_added = 2);
  ASSERT EXISTS (SELECT FROM charging_processes WHERE id = 2 AND end_date IS NULL);
  ASSERT EXISTS (SELECT FROM charging_processes WHERE id = 3 AND end_date IS NULL AND cost = 7);
  ASSERT EXISTS (SELECT FROM charging_processes WHERE id = 4 AND end_date IS NULL);
END $$;
SQL
}

run_release bin/teslamate eval 'Application.put_env(:teslamate, :import_directory, "import"); Code.eval_file("/etc/teslamate/recover.exs")'
test "$(sql -c 'SELECT count(*) FROM drives WHERE end_date IS NULL')" = 3
test "$(sql -c 'SELECT count(*) FROM charging_processes WHERE end_date IS NULL')" = 4

verify_recovery
versions='SELECT xmin FROM drives WHERE id = 1; SELECT xmin FROM charging_processes WHERE id = 1;'
first_run="$(sql -c "$versions")"
verify_recovery
test "$(sql -c "$versions")" = "$first_run"
