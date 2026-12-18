require "json"
require "../src/querious-cli"

private struct BenchResult
  include JSON::Serializable

  getter name : String
  getter iterations : Int32
  getter min_ms : Float64
  getter median_ms : Float64
  getter p95_ms : Float64
  getter ops_per_sec : Float64
  getter items_per_sec : Float64
  getter unit : String

  def initialize(
    @name : String,
    @iterations : Int32,
    @min_ms : Float64,
    @median_ms : Float64,
    @p95_ms : Float64,
    @ops_per_sec : Float64,
    @items_per_sec : Float64,
    @unit : String,
  )
  end
end

private struct BenchReport
  include JSON::Serializable

  getter shard : String
  getter benchmarks : Array(BenchResult)

  def initialize(@shard : String, @benchmarks : Array(BenchResult))
  end
end

private def run_bench(
  name : String,
  items_per_iter : Int64,
  unit : String,
  warmup : Int32 = 2,
  iterations : Int32 = 10,
  &block : -> Nil
) : BenchResult
  warmup.times { block.call }

  samples = Array(Float64).new(iterations)
  iterations.times do
    t0 = Time.instant
    block.call
    samples << (Time.instant - t0).total_milliseconds
  end

  samples.sort!
  min_ms = samples.first
  median_ms = if samples.size.odd?
                samples[samples.size // 2]
              else
                (samples[samples.size // 2 - 1] + samples[samples.size // 2]) / 2.0
              end
  p95_idx = ((samples.size - 1) * 0.95).ceil.to_i
  p95_ms = samples[Math.min(p95_idx, samples.size - 1)]

  ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
  items_per_sec = items_per_iter.to_f64 * ops_per_sec

  BenchResult.new(
    name: name,
    iterations: iterations,
    min_ms: min_ms.round(3),
    median_ms: median_ms.round(3),
    p95_ms: p95_ms.round(3),
    ops_per_sec: ops_per_sec.round(1),
    items_per_sec: items_per_sec.round(1),
    unit: unit,
  )
end

private def print_report(report : BenchReport, json_mode : Bool) : Nil
  if json_mode
    puts report.to_json
    return
  end

  puts "=== #{report.shard} benchmarks ==="
  puts "%-34s %5s %10s %10s %10s %14s %s" % {"benchmark", "iters", "min(ms)", "med(ms)", "p95(ms)", "throughput", "unit"}
  puts "-" * 96
  report.benchmarks.each do |b|
    puts "%-34s %5d %10.3f %10.3f %10.3f %14.1f %s" % {
      b.name, b.iterations, b.min_ms, b.median_ms, b.p95_ms, b.items_per_sec, b.unit,
    }
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchResult
sink = 0_i64

pool = Querious::Columnar::MemoryPool.new
session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))

schema = Querious::Columnar::Schema.new([
  Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
  Querious::Columnar::Field.new("service", Querious::Columnar::DataType.utf8_view, nullable: false),
  Querious::Columnar::Field.new("region", Querious::Columnar::DataType.utf8_view, nullable: false),
  Querious::Columnar::Field.new("latency_ms", Querious::Columnar::DataType.float64, nullable: false),
  Querious::Columnar::Field.new("ok", Querious::Columnar::DataType.boolean, nullable: false),
])

services = ["api-gateway", "checkout-svc", "payment-svc", "auth-svc", "search-svc"]
regions = ["us-east-1", "us-west-2", "eu-west-1", "ap-south-1"]
n = 10_000

ids = Array(Int64).new(n) { |i| i.to_i64 + 1_i64 }
svcs = Array(String).new(n) { |i| services[i % services.size] }
regs = Array(String).new(n) { |i| regions[i % regions.size] }
lats = Array(Float64).new(n) { |i| ((i % 500) + 1).to_f64 * 0.42 }
oks = Array(Bool).new(n) { |i| (i % 20) != 0 }

batch = Querious::Columnar::RecordBatch.new(schema, [
  Querious::Columnar::Int64Array.from_values(ids, pool: pool).as(Querious::Columnar::ColumnArray),
  Querious::Columnar::Utf8ViewArray.from_values(svcs, pool: pool).as(Querious::Columnar::ColumnArray),
  Querious::Columnar::Utf8ViewArray.from_values(regs, pool: pool).as(Querious::Columnar::ColumnArray),
  Querious::Columnar::Float64Array.from_values(lats, pool: pool).as(Querious::Columnar::ColumnArray),
  Querious::Columnar::BooleanArray.from_values(oks, pool: pool).as(Querious::Columnar::ColumnArray),
])

tbl = session.register_batches("requests", schema, [batch])
begin
  # 1. End-to-end CLI SQL execution + Table formatting over 10k rows
  results << run_bench("cli_sql_format_10k_rows", 10_000_i64, "rows/s", warmup: 2, iterations: 10) do
    out_batches = session.collect(session.sql("SELECT id, service, region, latency_ms, ok FROM requests WHERE latency_ms >= 0.0"))
    begin
      formatted = Querious::CLI::TableFormatter.format(schema, out_batches, Querious::CLI::OutputFormat::Table)
      sink &+= formatted.bytesize
    ensure
      out_batches.each(&.release)
    end
  end

  # 2. CLI NDJSON formatting over 10k rows
  results << run_bench("cli_format_json_10k_rows", 10_000_i64, "rows/s", warmup: 2, iterations: 10) do
    formatted = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Json)
    sink &+= formatted.bytesize
  end

  # 3. CLI RFC 4180 CSV formatting over 10k rows
  results << run_bench("cli_format_csv_10k_rows", 10_000_i64, "rows/s", warmup: 2, iterations: 10) do
    formatted = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Csv)
    sink &+= formatted.bytesize
  end
ensure
  tbl.release
end

raise "unreachable" if sink == -1_i64
print_report(BenchReport.new("querious-cli", results), json_mode)
