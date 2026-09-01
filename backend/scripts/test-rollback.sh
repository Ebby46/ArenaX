#!/usr/bin/env bash
# test-rollback.sh — Validate every migration can be applied, reverted,
# and re-applied without errors.
#
# Usage:
#   ./scripts/test-rollback.sh                  # rollback-test only
#   ./scripts/test-rollback.sh --with-backup    # take a pg_dump before testing
#   ./scripts/test-rollback.sh --health-check   # run post-step health checks
#   ./scripts/test-rollback.sh --all            # backup + health checks
#
# Env:
#   DATABASE_URL       (required) target Postgres connection string
#   MIGRATIONS_DIR     (optional, default ./migrations)
#
# What it does:
#   1. Verifies every migration has a matching .up and .down pair.
#   2. (Optional) Creates a pre-test backup via backup-database.sh.
#   3. For each migration in chronological order:
#      a. Apply the .up migration  → verify it applied
#      b. Apply the .down migration → verify it reverted
#      c. Re-apply the .up migration → verify it re-applied
#   4. (Optional) Runs health checks after the full cycle.
#   5. Prints a summary.
#
# Exit codes:
#   0  all migrations passed up→down→up
#   1  DATABASE_URL missing, migration dir missing, or at least one failure
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# ---------------------------------------------------------------------------
# Flags
# ---------------------------------------------------------------------------
with_backup=false
health_check=false

for arg in "$@"; do
  case "$arg" in
    --with-backup) with_backup=true ;;
    --health-check) health_check=true ;;
    --all) with_backup=true; health_check=true ;;
    -h|--help)
      sed -n '2,/^set /p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *)
      echo "Unknown flag: $arg" >&2
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------
if [ -z "${DATABASE_URL:-}" ]; then
  echo "DATABASE_URL must be set before running rollback tests." >&2
  exit 1
fi

migrations_dir="${MIGRATIONS_DIR:-./migrations}"

if [ ! -d "$migrations_dir" ]; then
  echo "Migration directory not found: $migrations_dir" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 1. Validate migration pairs
# ---------------------------------------------------------------------------
echo "=== Step 1: Validating migration file pairs ==="
./scripts/verify-migrations.sh "$migrations_dir"

# ---------------------------------------------------------------------------
# 2. Collect ordered migration versions
# ---------------------------------------------------------------------------
# Extract unique versions from .up.sql filenames, sorted chronologically.
mapfile -t versions < <(
  find "$migrations_dir" -maxdepth 1 -type f -name '*.up.sql' -printf '%f\n' \
    | sed -E 's/^([0-9]{14})_.*/\1/' \
    | sort -u
)

if [ ${#versions[@]} -eq 0 ]; then
  echo "No migrations found in $migrations_dir" >&2
  exit 1
fi

echo ""
echo "Found ${#versions[@]} migration(s) to test:"
for v in "${versions[@]}"; do
  echo "  - $v"
done
echo ""

# ---------------------------------------------------------------------------
# 3. (Optional) Pre-test backup
# ---------------------------------------------------------------------------
if [ "$with_backup" = true ]; then
  echo "=== Step 2: Creating pre-test backup ==="
  ./scripts/backup-database.sh
  echo ""
fi

# ---------------------------------------------------------------------------
# 4. up → down → up for each migration
# ---------------------------------------------------------------------------
passed=0
failed=0
skipped=0
failures=()

run_migrate_step() {
  local direction="$1"  # "up" or "down"
  local version="$2"
  local label="$3"

  local sql_file="$migrations_dir/${version}_*.${direction}.sql"
  # shellcheck disable=SC2086
  sql_file=$(ls $sql_file 2>/dev/null | head -1)

  if [ ! -f "$sql_file" ]; then
    echo "  SKIP: $label — file not found: $sql_file"
    ((skipped++)) || true
    return 0
  fi

  if [ "$direction" = "up" ]; then
    if sqlx migrate run --source "$migrations_dir" --version "$version" 2>&1; then
      echo "  PASS: $label"
      return 0
    fi
  else
    if sqlx migrate revert --source "$migrations_dir" 2>&1; then
      echo "  PASS: $label"
      return 0
    fi
  fi

  echo "  FAIL: $label"
  return 1
}

echo "=== Step 3: Running up → down → up for each migration ==="
echo ""

step_num=0
for version in "${versions[@]}"; do
  ((step_num++)) || true
  echo "--- Migration $step_num/${#versions[@]}: $version ---"

  # 4a. Apply up
  if ! run_migrate_step "up" "$version" "up ($version)"; then
    ((failed++)) || true
    failures+=("up failed: $version")
    echo "  ABORT: cannot continue after up failure"
    break
  fi

  # Health check after up
  if [ "$health_check" = true ]; then
    applied_count=$(psql "$DATABASE_URL" -t -A -c \
      "SELECT count(*) FROM _sqlx_migrations WHERE version = $version AND success = true;" 2>/dev/null || echo "0")
    if [ "$applied_count" -eq 0 ]; then
      echo "  FAIL: health check — migration $version not recorded in _sqlx_migrations"
      ((failed++)) || true
      failures+=("health check failed after up: $version")
      break
    fi
    echo "  PASS: health check — migration $version recorded"
  fi

  # 4b. Apply down (rollback)
  if ! run_migrate_step "down" "$version" "down ($version)"; then
    ((failed++)) || true
    failures+=("down failed: $version")
    echo "  ABORT: cannot continue after down failure"
    break
  fi

  # Health check after down
  if [ "$health_check" = true ]; then
    applied_count=$(psql "$DATABASE_URL" -t -A -c \
      "SELECT count(*) FROM _sqlx_migrations WHERE version = $version AND success = true;" 2>/dev/null || echo "0")
    if [ "$applied_count" -ne 0 ]; then
      echo "  FAIL: health check — migration $version still recorded after rollback"
      ((failed++)) || true
      failures+=("health check failed after down: $version")
      break
    fi
    echo "  PASS: health check — migration $version reverted"
  fi

  # 4c. Re-apply up
  if ! run_migrate_step "up" "$version" "re-up ($version)"; then
    ((failed++)) || true
    failures+=("re-up failed: $version")
    echo "  ABORT: cannot continue after re-up failure"
    break
  fi

  # Health check after re-up
  if [ "$health_check" = true ]; then
    applied_count=$(psql "$DATABASE_URL" -t -A -c \
      "SELECT count(*) FROM _sqlx_migrations WHERE version = $version AND success = true;" 2>/dev/null || echo "0")
    if [ "$applied_count" -eq 0 ]; then
      echo "  FAIL: health check — migration $version not recorded after re-up"
      ((failed++)) || true
      failures+=("health check failed after re-up: $version")
      break
    fi
    echo "  PASS: health check — migration $version re-applied"
  fi

  ((passed++)) || true
  echo ""
done

# ---------------------------------------------------------------------------
# 5. Final health check
# ---------------------------------------------------------------------------
if [ "$health_check" = true ] && [ "$failed" -eq 0 ]; then
  echo "=== Step 4: Final health checks ==="

  # Verify no dirty migrations
  dirty_count=$(psql "$DATABASE_URL" -t -A -c \
    "SELECT count(*) FROM _sqlx_migrations WHERE success = false;" 2>/dev/null || echo "-1")
  if [ "$dirty_count" = "-1" ]; then
    echo "  WARN: could not query _sqlx_migrations (table may not exist yet)"
  elif [ "$dirty_count" -gt 0 ]; then
    echo "  FAIL: $dirty_count dirty migration(s) detected"
    ((failed++)) || true
    failures+=("$dirty_count dirty migration(s)")
  else
    echo "  PASS: no dirty migrations"
  fi

  # Verify all migrations are applied
  total_up=$(find "$migrations_dir" -maxdepth 1 -type f -name '*.up.sql' | wc -l)
  applied_count=$(psql "$DATABASE_URL" -t -A -c \
    "SELECT count(*) FROM _sqlx_migrations WHERE success = true;" 2>/dev/null || echo "0")
  if [ "$applied_count" -lt "$total_up" ]; then
    echo "  FAIL: only $applied_count of $total_up migrations applied"
    ((failed++)) || true
    failures+=("applied count mismatch: $applied_count/$total_up")
  else
    echo "  PASS: all $total_up migrations applied"
  fi

  echo ""
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo "============================================="
echo "  Migration Rollback Test Summary"
echo "============================================="
echo "  Migrations tested: ${#versions[@]}"
echo "  Passed:            $passed"
echo "  Failed:            $failed"
echo "  Skipped:           $skipped"
echo "============================================="

if [ "$failed" -gt 0 ]; then
  echo ""
  echo "Failures:"
  for f in "${failures[@]}"; do
    echo "  ✗ $f"
  done
  echo ""
  echo "ROLLBACK TEST FAILED"
  exit 1
fi

echo ""
echo "ROLLBACK TEST PASSED — all migrations survived up → down → up"
exit 0
