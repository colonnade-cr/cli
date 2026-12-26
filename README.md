# querious-cli

Interactive multiline SQL REPL, columnar result formatter, live `MaterializedView` renderer, and `querious` CLI binary—the Crystal counterpart to Apache DataFusion's `datafusion-cli`.

## Features

- **Interactive multiline SQL REPL (`Querious::CLI::App`):** Powered by `I3oris/reply` with syntax-aware multiline input, command history, `\dt` / `\d` / `\load` / `\timing` meta-commands, and non-interactive script/flag execution (`run_argv`).
- **Rich output formatting (`Querious::CLI::TableFormatter`):** Renders `Arrow::RecordBatch`es and live `MaterializedView` snapshots as Unicode tables, Markdown, CSV, TSV, JSON/NDJSON, or expanded vertical output with optional ANSI color and row truncation.
- **Batteries-included cloud & format wiring:** Pre-wired with `arrow-parquet`, `arrow-vortex`, `arrow-delta`, `querious-connectors` (CSV/NDJSON/Listing), cloud object store URI routers for `s3://` (`object-store-s3`), `gs://` (`object-store-gcs`), `az://` / `abfs://` / `abfss://` (`object-store-azure`), and `http[s]://` (`object_stores.cr`), `querious-functions`, and `querious-metrics` (`EXPLAIN ANALYZE` & `system.*`).
- **Standalone executable target:** Builds the `querious` CLI binary directly via `targets.querious` (`src/querious_cli.cr`).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  querious-cli:
    github: querious-cr/cli
    branch: main
```

**Native prerequisites:**
- `libzstd-dev` and `pkg-config` (via `arrow-parquet`, `arrow-vortex`, and `querious-connectors`)
- `libssl-dev` (via `object-store-s3`, `object-store-gcs`, `object-store-azure`, and `querious-metrics`)
- Rust toolchain (`cargo` / `rustc`) for building `arrow-vortex`'s static `pco_shim` (`postinstall` runs `make -C native`)

Build the standalone CLI binary from this shard:

```bash
shards build --release -Dexecution_context
./bin/querious
```

Queries run on every CPU core by default. Use `--threads N` or `\set threads N` to limit that. As in most parallel engines, rows come back in no particular order without an `ORDER BY`.

## Quick Example

```crystal
require "querious-cli"

session = Querious::Session.new
session.register_builtin_functions

plan = session.sql("SELECT 'querious' AS engine, 42 AS answer")
batches = session.collect(plan)
puts Querious::CLI::TableFormatter.format(plan.schema, batches)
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
