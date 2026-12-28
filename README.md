# colonnade-cli

Interactive multiline SQL REPL, columnar result formatter, live `MaterializedView` renderer, and `colonnade` CLI binary—the Crystal counterpart to Apache DataFusion's `datafusion-cli`.

## Features

- **Interactive multiline SQL REPL (`Colonnade::CLI::App`):** Powered by `I3oris/reply` with syntax-aware multiline input, command history, `\dt` / `\d` / `\load` / `\timing` meta-commands, and non-interactive script/flag execution (`run_argv`).
- **Rich output formatting (`Colonnade::CLI::TableFormatter`):** Renders `Arrow::RecordBatch`es and live `MaterializedView` snapshots as Unicode tables, Markdown, CSV, TSV, JSON/NDJSON, or expanded vertical output with optional ANSI color and row truncation.
- **Batteries-included cloud & format wiring:** Pre-wired with `arrow-parquet`, `arrow-vortex`, `arrow-delta`, `colonnade-connectors` (CSV/NDJSON/Listing), cloud object store URI routers for `s3://` (`object-store-s3`), `gs://` (`object-store-gcs`), `az://` / `abfs://` / `abfss://` (`object-store-azure`), and `http[s]://` (`object_stores.cr`), `colonnade-functions`, and `colonnade-metrics` (`EXPLAIN ANALYZE` & `system.*`).
- **Standalone executable target:** Builds the `colonnade` CLI binary directly via `targets.colonnade` (`src/colonnade_cli.cr`).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  colonnade-cli:
    github: colonnade-cr/cli
    branch: main
```

**Native prerequisites:**
- `libzstd-dev` and `pkg-config` (via `arrow-parquet`, `arrow-vortex`, and `colonnade-connectors`)
- `libssl-dev` (via `object-store-s3`, `object-store-gcs`, `object-store-azure`, and `colonnade-metrics`)
- Rust toolchain (`cargo` / `rustc`) for building `arrow-vortex`'s static `pco_shim` (`postinstall` runs `make -C native`)

Build the standalone CLI binary from this shard:

```bash
shards build --release -Dexecution_context
./bin/colonnade
```

Queries run on every CPU core by default. Use `--threads N` or `\set threads N` to limit that. As in most parallel engines, rows come back in no particular order without an `ORDER BY`.

## Quick Example

```crystal
require "colonnade-cli"

session = Colonnade::Session.new
session.register_builtin_functions

plan = session.sql("SELECT 'colonnade' AS engine, 42 AS answer")
batches = session.collect(plan)
puts Colonnade::CLI::TableFormatter.format(plan.schema, batches)
batches.each(&.release)
```

## Testing & Benchmarking

```bash
crystal spec
crystal spec -Dexecution_context
crystal run --release -Dexecution_context bench/benchmark.cr
```

## License

MIT — see [LICENSE](LICENSE).
