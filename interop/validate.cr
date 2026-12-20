require "file_utils"
require "json"
require "process"
require "../src/querious-cli"

# Self-contained black-box CLI end-to-end validator for `querious-cli`:
#   1. Compiles the real `querious` binary (`src/querious_cli.cr`) into a temp dir.
#   2. Generates Parquet, CSV, JSON/NDJSON, and Vortex fixtures using Querious's own writers.
#   3. Exercises the compiled `querious` subprocess across all formats, flags, stdin/stdout,
#      schema inspection, and error/stderr paths.
#   4. Feeds the CLI's exported CSV, NDJSON, and JSON-Array output directly into DuckDB
#      (`read_csv_auto` / `read_json_auto`) to verify 100% standards-compliant output.
#
# Run standalone from `shards/querious-cli`:
#   crystal run -Dexecution_context interop/validate.cr

def assert_true(cond : Bool, msg : String) : Nil
  raise "ASSERTION FAILED: #{msg}" unless cond
end

def assert_eq(actual, expected, msg : String) : Nil
  unless actual == expected
    raise "ASSERTION FAILED: #{msg} (expected #{expected.inspect}, got #{actual.inspect})"
  end
end

def assert_close(actual : Float64, expected : Float64, eps : Float64, msg : String) : Nil
  unless (actual - expected).abs <= eps
    raise "ASSERTION FAILED: #{msg} (expected #{expected} +/- #{eps}, got #{actual})"
  end
end

def run_cmd(
  exe : String,
  args : Array(String),
  stdin_str : String? = nil,
  chdir : String? = nil,
) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  in_io = stdin_str ? IO::Memory.new(stdin_str) : Process::Redirect::Close
  status = Process.run(exe, args, input: in_io, output: out_io, error: err_io, chdir: chdir)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

def find_binary(name : String, fallbacks : Array(String)) : String
  if found = Process.find_executable(name)
    return found
  end
  fallbacks.each do |candidate|
    return candidate if File.exists?(candidate) && File::Info.executable?(candidate)
  end
  raise "#{name} executable not found in PATH or fallback locations"
end

puts "========================================================================"
puts "querious-cli Black-Box Subprocess & DuckDB Interop Validation"
puts "========================================================================"

t0 = Time.instant
shard_dir = File.expand_path("..", __DIR__)
crystal_bin = find_binary("crystal", ["/opt/homebrew/bin/crystal", "/usr/local/bin/crystal", "/usr/bin/crystal"])
duckdb_bin = find_binary("duckdb", ["/opt/homebrew/bin/duckdb", "/usr/local/bin/duckdb", "/usr/bin/duckdb"])

work_dir = File.tempname("querious_cli_interop")
Dir.mkdir_p(work_dir)

begin
  # --------------------------------------------------------------------------
  # 1. Compile the real `querious` CLI binary into temp dir
  # --------------------------------------------------------------------------
  cli_bin = File.join(work_dir, "querious")
  build_args = ["build", "src/querious_cli.cr", "-o", cli_bin]
  {% if flag?(:execution_context) %}
    build_args << "-Dexecution_context"
  {% end %}

  t_build = Time.instant
  rc, _build_out, build_err = run_cmd(crystal_bin, build_args, chdir: shard_dir)
  assert_true(rc == 0, "crystal build failed (exit=#{rc}):\n#{build_err}")
  assert_true(File.exists?(cli_bin) && File::Info.executable?(cli_bin), "compiled querious binary missing at #{cli_bin}")
  puts "  [PASS] 1. Compiled real querious CLI binary (#{sprintf("%.2f", (Time.instant - t_build).total_seconds)}s)"

  # --------------------------------------------------------------------------
  # 2. Generate Parquet, CSV, JSON/NDJSON, and Vortex fixtures (pure Crystal)
  # --------------------------------------------------------------------------
  parquet_path = File.join(work_dir, "orders.parquet")
  csv_path = File.join(work_dir, "orders.csv")
  ndjson_path = File.join(work_dir, "orders.ndjson")
  json_path = File.join(work_dir, "orders.json")
  vortex_path = File.join(work_dir, "orders.vortex")
  regions_csv = File.join(work_dir, "regions.csv")
  sql_script = File.join(work_dir, "report.sql")

  rows = [
    {1_i64, "nyc", "hardware", 120.50, true, "fast delivery"},
    {2_i64, "sf", "software", 250.00, true, "enterprise, tier-1"},
    {3_i64, "nyc", "software", 80.25, false, "renewal \"q4\""},
    {4_i64, "austin", "hardware", 45.75, true, "standard"},
    {5_i64, "sf", "hardware", 199.50, true, "priority, express"},
    {6_i64, "nyc", "hardware", 54.00, true, "local pickup"},
  ]
  # Canonical totals:
  #   total rows = 6, sum(amount) = 750.0, active count = 5
  #   by city (ORDER BY city ASC):
  #     austin: cnt=1, sum=45.75
  #     nyc:    cnt=3, sum=254.75
  #     sf:     cnt=2, sum=449.50

  pool = Querious::Columnar::MemoryPool.new
  begin
    seed_session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
    schema = Querious::Columnar::Schema.new([
      Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
      Querious::Columnar::Field.new("city", Querious::Columnar::DataType.utf8_view, nullable: false),
      Querious::Columnar::Field.new("category", Querious::Columnar::DataType.utf8_view, nullable: false),
      Querious::Columnar::Field.new("amount", Querious::Columnar::DataType.float64, nullable: false),
      Querious::Columnar::Field.new("active", Querious::Columnar::DataType.boolean, nullable: false),
      Querious::Columnar::Field.new("note", Querious::Columnar::DataType.utf8_view, nullable: false),
    ])

    batch = Querious::Columnar::RecordBatch.new(schema, [
      Querious::Columnar::Int64Array.from_values(rows.map(&.[0]), pool: pool),
      Querious::Columnar::Utf8ViewArray.from_values(rows.map(&.[1]), pool: pool),
      Querious::Columnar::Utf8ViewArray.from_values(rows.map(&.[2]), pool: pool),
      Querious::Columnar::Float64Array.from_values(rows.map(&.[3]), pool: pool),
      Querious::Columnar::BooleanArray.from_values(rows.map(&.[4]), pool: pool),
      Querious::Columnar::Utf8ViewArray.from_values(rows.map(&.[5]), pool: pool),
    ] of Querious::Columnar::ColumnArray)

    tbl = seed_session.register_batches("seed_orders", schema, [batch])
    begin
      seed_session.write_parquet(seed_session.table("seed_orders"), parquet_path)
      seed_session.write_csv(seed_session.table("seed_orders"), csv_path)
      seed_session.write_vortex(seed_session.table("seed_orders"), vortex_path)
    ensure
      tbl.release
    end
  ensure
    pool.trim_cache
  end
  assert_eq(pool.used_bytes, 0_i64, "fixture generator MemoryPool used_bytes == 0")
  assert_eq(pool.live_allocations, 0_i64, "fixture generator MemoryPool live_allocations == 0")

  ndjson_payload = String.build do |io|
    rows.each do |id, city, category, amount, active, note|
      JSON.build(io) do |j|
        j.object do
          j.field "id", id
          j.field "city", city
          j.field "category", category
          j.field "amount", amount
          j.field "active", active
          j.field "note", note
        end
      end
      io << '\n'
    end
  end
  File.write(ndjson_path, ndjson_payload)
  File.write(json_path, ndjson_payload)
  File.write(regions_csv, "city,region\nnyc,east\nsf,west\naustin,south\n")
  File.write(sql_script, <<-SQL)
    -- Aggregated report script
    SELECT city, COUNT(*) AS cnt, SUM(amount) AS total
    FROM orders
    GROUP BY city
    ORDER BY city ASC;
  SQL
  puts "  [PASS] 2. Generated Parquet, CSV, JSON/NDJSON, and Vortex fixtures (0 MemoryPool leaks)"

  # --------------------------------------------------------------------------
  # 3. Subprocess checks: --help, --version, schema inspection (\dt, \d)
  # --------------------------------------------------------------------------
  rc, stdout, err = run_cmd(cli_bin, ["--help"])
  assert_eq(rc, 0, "--help exit code")
  assert_true(stdout.includes?("Usage: querious") && stdout.includes?("--format") && stdout.includes?("--load"), "--help output")
  assert_eq(err, "", "--help stderr empty")

  rc, stdout, err = run_cmd(cli_bin, ["--version"])
  assert_eq(rc, 0, "--version exit code")
  assert_eq(stdout.strip, "querious #{Querious::VERSION}", "--version text")
  assert_eq(err, "", "--version stderr empty")

  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "-c", "\\dt"])
  assert_eq(rc, 0, "\\dt exit code (stderr=#{err})")
  assert_true(stdout.includes?("orders") && stdout.includes?("public"), "\\dt lists loaded table")

  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "-c", "\\d orders"])
  assert_eq(rc, 0, "\\d orders exit code (stderr=#{err})")
  assert_true(stdout.includes?("city") && stdout.includes?("amount") && stdout.includes?("Int64") && stdout.includes?("Float64"), "\\d describes schema")
  puts "  [PASS] 3. Verified --help, --version, --load, \\dt, and \\d schema inspection"

  # --------------------------------------------------------------------------
  # 4. Direct querying of Parquet, CSV, JSON, NDJSON, and Vortex files
  # --------------------------------------------------------------------------
  expected_city_agg = [
    "city,cnt,total",
    "austin,1,45.75",
    "nyc,3,254.75",
    "sf,2,449.5",
  ]
  [
    {"parquet", parquet_path},
    {"csv", csv_path},
    {"ndjson", ndjson_path},
    {"json", json_path},
    {"vortex", vortex_path},
  ].each do |label, fpath|
    sql = "SELECT city, COUNT(*) AS cnt, SUM(amount) AS total FROM '#{fpath}' GROUP BY city ORDER BY city ASC"
    rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--format", "csv", "-c", sql])
    assert_eq(rc, 0, "direct #{label} query exit code (stderr=#{err})")
    assert_eq(stdout.lines, expected_city_agg, "direct #{label} aggregation output")
    assert_eq(err, "", "direct #{label} stderr empty")
  end

  # Cross-format JOIN via --data-path (-p) joining Vortex + CSV
  rc, stdout, err = run_cmd(cli_bin, [
    "--quiet",
    "-p", work_dir,
    "-F", "csv",
    "-c", "SELECT r.region AS region, COUNT(*) AS cnt, SUM(o.amount) AS total FROM 'orders.vortex' o JOIN 'regions.csv' r ON o.city = r.city GROUP BY r.region ORDER BY region ASC",
  ])
  assert_eq(rc, 0, "Vortex+CSV join via --data-path (stderr=#{err})")
  assert_eq(stdout.lines, ["region,cnt,total", "east,3,254.75", "south,1,45.75", "west,2,449.5"], "Vortex+CSV join output")
  puts "  [PASS] 4. Direct querying identical across Parquet, CSV, JSON, NDJSON, Vortex + cross-format JOIN"

  # --------------------------------------------------------------------------
  # 5. All CLI output formats, -f script, --maxrows, and STDIN piping
  # --------------------------------------------------------------------------
  agg_sql = "SELECT city, COUNT(*) AS cnt, SUM(amount) AS total FROM orders GROUP BY city ORDER BY city ASC"

  # table
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "table", "-c", agg_sql])
  assert_eq(rc, 0, "--format table (stderr=#{err})")
  assert_true(stdout.includes?("┌") && stdout.includes?("austin") && stdout.includes?("(3 rows)"), "--format table content")

  # markdown
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "markdown", "-c", agg_sql])
  assert_eq(rc, 0, "--format markdown (stderr=#{err})")
  assert_true(stdout.includes?("| city") && stdout.includes?("---:") && stdout.includes?("254.75"), "--format markdown content")

  # tsv
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "tsv", "-c", agg_sql])
  assert_eq(rc, 0, "--format tsv (stderr=#{err})")
  assert_eq(stdout.lines, ["city\tcnt\ttotal", "austin\t1\t45.75", "nyc\t3\t254.75", "sf\t2\t449.5"], "--format tsv content")

  # ndjson / json
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "ndjson", "-c", agg_sql])
  assert_eq(rc, 0, "--format ndjson (stderr=#{err})")
  assert_eq(stdout.lines.size, 3, "--format ndjson row count")
  assert_eq(JSON.parse(stdout.lines[1])["city"].as_s, "nyc", "--format ndjson row 1 city")
  assert_close(JSON.parse(stdout.lines[1])["total"].as_f, 254.75, 1e-6, "--format ndjson row 1 total")

  # json-array
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "json-array", "-c", agg_sql])
  assert_eq(rc, 0, "--format json-array (stderr=#{err})")
  arr = JSON.parse(stdout).as_a
  assert_eq(arr.size, 3, "--format json-array element count")
  assert_eq(arr[2]["city"].as_s, "sf", "--format json-array row 2 city")

  # json-pretty
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "json-pretty", "-c", agg_sql])
  assert_eq(rc, 0, "--format json-pretty (stderr=#{err})")
  assert_true(stdout.lines.size > 6, "--format json-pretty multiline")
  assert_eq(JSON.parse(stdout).as_a.size, 3, "--format json-pretty parsed size")

  # expanded
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "expanded", "-c", agg_sql])
  assert_eq(rc, 0, "--format expanded (stderr=#{err})")
  assert_true(stdout.includes?("RECORD 1") && stdout.includes?("RECORD 3") && stdout.includes?("(3 rows)"), "--format expanded content")

  # -f SQL script file + --maxrows truncation
  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "csv", "-f", sql_script])
  assert_eq(rc, 0, "-f script exit code (stderr=#{err})")
  assert_eq(stdout.lines, expected_city_agg, "-f script output")

  rc, stdout, err = run_cmd(cli_bin, ["--quiet", "--load", "orders=#{parquet_path}", "--format", "csv", "--maxrows", "2", "-c", agg_sql])
  assert_eq(rc, 0, "--maxrows exit code (stderr=#{err})")
  assert_eq(stdout.lines, expected_city_agg[0..2], "--maxrows 2 output")

  # Piped STDIN -> STDOUT (interleaved \format + SQL reading Vortex file directly)
  piped_sql = "\\format csv\nSELECT id, city, amount FROM '#{vortex_path}' WHERE active = true ORDER BY id ASC;\n"
  rc, stdout, err = run_cmd(cli_bin, ["--quiet"], stdin_str: piped_sql)
  assert_eq(rc, 0, "piped stdin exit code (stderr=#{err})")
  assert_eq(stdout.lines, [
    "id,city,amount",
    "1,nyc,120.5",
    "2,sf,250.0",
    "4,austin,45.75",
    "5,sf,199.5",
    "6,nyc,54.0",
  ], "piped stdin -> stdout output")
  assert_eq(err, "", "piped stdin stderr empty")
  puts "  [PASS] 5. Verified all 8 output formats, -f script, --maxrows, and piped STDIN->STDOUT"

  # --------------------------------------------------------------------------
  # 6. Error handling: non-zero exit code + clean error message on STDERR
  # --------------------------------------------------------------------------
  error_cases = [
    {"invalid SQL syntax", ["--quiet", "-c", "SELECT FROM WHERE"]},
    {"nonexistent table", ["--quiet", "-c", "SELECT * FROM no_such_table_xyz"]},
    {"missing script file", ["--quiet", "-f", File.join(work_dir, "does_not_exist.sql")]},
    {"missing load file", ["--quiet", "--load", File.join(work_dir, "missing.parquet"), "-c", "SELECT 1"]},
    {"unknown CLI flag", ["--totally-unknown-flag"]},
    {"invalid output format", ["--format", "xml", "-c", "SELECT 1"]},
  ]
  error_cases.each do |label, args|
    rc, stdout, err = run_cmd(cli_bin, args)
    assert_true(rc != 0, "#{label}: expected non-zero exit code, got #{rc}")
    assert_true(err.includes?("Error:"), "#{label}: expected clean 'Error:' on stderr, got stderr=#{err.inspect}, stdout=#{stdout.inspect}")
    assert_eq(stdout, "", "#{label}: expected empty stdout on error, got #{stdout.inspect}")
  end
  puts "  [PASS] 6. Verified non-zero exit codes and clean STDERR error messages (empty STDOUT)"

  # --------------------------------------------------------------------------
  # 7. Export CSV, NDJSON, and JSON-Array via CLI -> validate with DuckDB!
  # --------------------------------------------------------------------------
  full_sql = "SELECT id, city, category, amount, active, note FROM '#{parquet_path}' ORDER BY id ASC"
  exported_csv = File.join(work_dir, "cli_export.csv")
  exported_ndjson = File.join(work_dir, "cli_export.ndjson")
  exported_jarr = File.join(work_dir, "cli_export_array.json")

  rc, csv_out, err = run_cmd(cli_bin, ["--quiet", "--format", "csv", "-c", full_sql])
  assert_eq(rc, 0, "CLI CSV export (stderr=#{err})")
  File.write(exported_csv, csv_out)

  rc, ndjson_out, err = run_cmd(cli_bin, ["--quiet", "--format", "ndjson", "-c", full_sql])
  assert_eq(rc, 0, "CLI NDJSON export (stderr=#{err})")
  File.write(exported_ndjson, ndjson_out)

  rc, jarr_out, err = run_cmd(cli_bin, ["--quiet", "--format", "json-array", "-c", full_sql])
  assert_eq(rc, 0, "CLI JSON-Array export (stderr=#{err})")
  File.write(exported_jarr, jarr_out)

  # Validate CSV export via DuckDB read_csv_auto
  duck_csv_sql = <<-SQL
    SELECT
      CAST(COUNT(*) AS BIGINT) AS row_cnt,
      CAST(SUM(id) AS BIGINT) AS id_sum,
      CAST(ROUND(SUM(amount), 2) AS DOUBLE) AS amt_sum,
      CAST(SUM(CASE WHEN active THEN 1 ELSE 0 END) AS BIGINT) AS active_cnt,
      MIN(note) AS min_note,
      MAX(note) AS max_note
    FROM read_csv_auto('#{exported_csv}', header=true)
  SQL
  rc, duck_out, duck_err = run_cmd(duckdb_bin, ["-json", "-c", duck_csv_sql])
  assert_eq(rc, 0, "DuckDB read_csv_auto failed (stderr=#{duck_err})")
  d_csv = JSON.parse(duck_out).as_a[0]
  assert_eq(d_csv["row_cnt"].as_i64, 6_i64, "DuckDB CSV row_cnt")
  assert_eq(d_csv["id_sum"].as_i64, 21_i64, "DuckDB CSV id_sum")
  assert_close(d_csv["amt_sum"].as_f, 750.0, 1e-6, "DuckDB CSV amt_sum")
  assert_eq(d_csv["active_cnt"].as_i64, 5_i64, "DuckDB CSV active_cnt")
  assert_eq(d_csv["min_note"].as_s, "enterprise, tier-1", "DuckDB CSV quoted comma string preserved")
  assert_eq(d_csv["max_note"].as_s, "standard", "DuckDB CSV max_note")

  # Also check the embedded double-quote string row in DuckDB CSV
  rc, duck_q_out, duck_q_err = run_cmd(duckdb_bin, [
    "-json", "-c",
    "SELECT note FROM read_csv_auto('#{exported_csv}', header=true) WHERE id = 3",
  ])
  assert_eq(rc, 0, "DuckDB CSV quote-escape query (stderr=#{duck_q_err})")
  assert_eq(JSON.parse(duck_q_out).as_a[0]["note"].as_s, "renewal \"q4\"", "DuckDB CSV embedded quotes preserved")

  # Validate NDJSON and JSON-Array exports via DuckDB read_json_auto
  [{"ndjson", exported_ndjson}, {"json-array", exported_jarr}].each do |fmt_label, jpath|
    duck_json_sql = <<-SQL
      SELECT
        city,
        COUNT(*) AS cnt,
        ROUND(SUM(amount), 2) AS total,
        STRING_AGG(note, '|' ORDER BY id) AS notes
      FROM read_json_auto('#{jpath}')
      GROUP BY city
      ORDER BY city ASC
    SQL
    rc, dj_out, dj_err = run_cmd(duckdb_bin, ["-json", "-c", duck_json_sql])
    assert_eq(rc, 0, "DuckDB read_json_auto (#{fmt_label}) failed (stderr=#{dj_err})")
    parsed = JSON.parse(dj_out).as_a
    assert_eq(parsed.size, 3, "DuckDB #{fmt_label} group count")
    assert_eq(parsed[0]["city"].as_s, "austin", "DuckDB #{fmt_label} row 0 city")
    assert_eq(parsed[0]["cnt"].as_i64, 1_i64, "DuckDB #{fmt_label} row 0 cnt")
    assert_close(parsed[0]["total"].as_f, 45.75, 1e-6, "DuckDB #{fmt_label} row 0 total")

    assert_eq(parsed[1]["city"].as_s, "nyc", "DuckDB #{fmt_label} row 1 city")
    assert_eq(parsed[1]["cnt"].as_i64, 3_i64, "DuckDB #{fmt_label} row 1 cnt")
    assert_close(parsed[1]["total"].as_f, 254.75, 1e-6, "DuckDB #{fmt_label} row 1 total")
    assert_eq(parsed[1]["notes"].as_s, "fast delivery|renewal \"q4\"|local pickup", "DuckDB #{fmt_label} nyc notes")

    assert_eq(parsed[2]["city"].as_s, "sf", "DuckDB #{fmt_label} row 2 city")
    assert_eq(parsed[2]["cnt"].as_i64, 2_i64, "DuckDB #{fmt_label} row 2 cnt")
    assert_close(parsed[2]["total"].as_f, 449.50, 1e-6, "DuckDB #{fmt_label} row 2 total")
    assert_eq(parsed[2]["notes"].as_s, "enterprise, tier-1|priority, express", "DuckDB #{fmt_label} sf notes")
  end
  puts "  [PASS] 7. DuckDB validated CLI CSV, NDJSON, and JSON-Array exports (exact sums, counts, & escaped strings)"
ensure
  FileUtils.rm_rf(work_dir)
end

elapsed = (Time.instant - t0).total_seconds
puts "PASS: querious-cli black-box & DuckDB validation succeeded in #{sprintf("%.2f", elapsed)}s!"
