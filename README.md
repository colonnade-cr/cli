# querious-cli

Interactive multiline SQL REPL, columnar result formatter, live `MaterializedView` renderer, and `querious` CLI binary—the Crystal counterpart to Apache DataFusion's `datafusion-cli`.

## Features

- **Interactive multiline SQL REPL (`Querious::CLI::App`):** Powered by `I3oris/reply` with syntax-aware multiline input, command history, `\dt` / `\d` / `\load` / `\timing` meta-commands, and non-interactive script/flag execution (`run_argv`).
- **Rich output formatting (`Querious::CLI::TableFormatter`):** Renders `RecordBatch`es and live `MaterializedView` snapshots as Unicode tables, Markdown, CSV, or JSON with optional ANSI color and row truncation.
- **Batteries-included data loading:** Pre-wired with `querious-parquet`, `querious-vortex`, `querious-delta`, `querious-connectors` (CSV/NDJSON/Listing), `querious-s3` (automatic object store URI setup via `object_stores.cr`), `querious-functions`, and `querious-metrics` (`EXPLAIN ANALYZE` & `system.*`).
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
- `libzstd-dev` and `pkg-config` (via `querious-parquet`, `querious-vortex`, and `querious-connectors`)
- `libssl-dev` (via `querious-s3` and `querious-metrics`)
- Rust toolchain (`cargo` / `rustc`) for building `querious-vortex`'s static `pco_shim` (`postinstall` runs `make -C native`)

Build the standalone CLI binary from this shard:

```bash
shards build --release -Dexecution_context
./bin/querious
```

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
