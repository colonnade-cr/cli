require "./spec_helper"
require "file_utils"
require "json"

describe "Colonnade::CLI::TableFormatter" do
  it "formats RecordBatches in Table, Markdown, Csv, and Json modes including NULLs and SelectionVectors" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([
        Arrow::Field.new("name", Arrow::DataType.utf8_view, nullable: true),
        Arrow::Field.new("score", Arrow::DataType.int64, nullable: true),
        Arrow::Field.new("active", Arrow::DataType.boolean, nullable: false),
      ])

      batch = Arrow::RecordBatch.new(schema, [
        Arrow::Utf8ViewArray.from_nullable(["alice", "bob, \"jr\"", nil], pool: pool),
        Arrow::Int64Array.from_nullable([100_i64, 5_i64, nil], pool: pool),
        Arrow::BooleanArray.from_values([true, false, true], pool: pool),
      ] of Arrow::ColumnArray)

      begin
        # Table (box-drawing, right-aligned numbers, left-aligned strings, NULL)
        table_str = Colonnade::CLI::TableFormatter.format(schema, [batch], Colonnade::CLI::OutputFormat::Table)
        table_str.should contain("┌")
        table_str.should contain("│ name")
        table_str.should contain("│   100 │")
        table_str.should contain("│     5 │")
        table_str.should contain("│ NULL")
        table_str.should contain("(3 rows)")

        # Markdown
        md_str = Colonnade::CLI::TableFormatter.format(schema, [batch], Colonnade::CLI::OutputFormat::Markdown)
        md_lines = md_str.lines
        md_lines.size.should eq(5)
        md_lines[0].should contain("| name")
        md_lines[1].should contain("---:") # right-aligned numeric column
        md_lines[4].should contain("NULL")

        # RFC 4180 CSV
        csv_str = Colonnade::CLI::TableFormatter.format(schema, [batch], Colonnade::CLI::OutputFormat::Csv)
        csv_lines = csv_str.lines
        csv_lines.should eq([
          "name,score,active",
          "alice,100,true",
          "\"bob, \"\"jr\"\"\",5,false",
          ",,true",
        ])

        # NDJSON
        json_str = Colonnade::CLI::TableFormatter.format(schema, [batch], Colonnade::CLI::OutputFormat::Json)
        json_lines = json_str.lines
        json_lines.size.should eq(3)
        j0 = JSON.parse(json_lines[0])
        j0["name"].as_s.should eq("alice")
        j0["score"].as_i64.should eq(100_i64)
        j0["active"].as_bool.should be_true
        j2 = JSON.parse(json_lines[2])
        j2["name"].raw.should be_nil
        j2["score"].raw.should be_nil

        # SelectionVector respect
        sel = Arrow::SelectionVector.from_indices([0_u32, 2_u32], pool: pool)
        filtered = batch.with_selection(sel, pool)
        begin
          sel_csv = Colonnade::CLI::TableFormatter.format(schema, [filtered], Colonnade::CLI::OutputFormat::Csv)
          sel_csv.lines.should eq([
            "name,score,active",
            "alice,100,true",
            ",,true",
          ])
        ensure
          filtered.release
          sel.release
        end
      ensure
        batch.release
      end
    end
  end

  it "renders live EMIT CHANGES MaterializedView snapshots" do
    with_checked_pool do |pool|
      schema = Arrow::Schema.new([
        Arrow::Field.new("region", Arrow::DataType.utf8_view, nullable: false),
        Arrow::Field.new("total", Arrow::DataType.int64, nullable: false),
      ])
      view = Colonnade::MaterializedView.new(schema)

      # Apply +I ("east", 10), then -U ("east", 10) and +U ("east", 42)
      ops = Arrow::Int8Array.from_values([
        Colonnade::ChangelogOp::Insert.value,
        Colonnade::ChangelogOp::UpdateBefore.value,
        Colonnade::ChangelogOp::UpdateAfter.value,
      ], pool: pool)
      batch = Arrow::RecordBatch.new(
        schema,
        [
          Arrow::Utf8ViewArray.from_values(["east", "east", "east"], pool: pool),
          Arrow::Int64Array.from_values([10_i64, 10_i64, 42_i64], pool: pool),
        ] of Arrow::ColumnArray,
        ops: ops,
      )
      begin
        view.apply_batch(batch)
      ensure
        batch.release
      end

      io = IO::Memory.new
      Colonnade::CLI::TableFormatter.render_materialized_view(view, io, clear_screen: true)
      rendered = io.to_s
      rendered.starts_with?("\e[2J\e[H").should be_true
      rendered.should contain("east")
      rendered.should contain("42")
      rendered.should_not contain("10")
      rendered.should contain("(1 row)")
    end
  end
end

describe "Colonnade::CLI::App & SqlReplyReader" do
  it "handles multiline continuation rules in SqlReplyReader" do
    reader = Colonnade::CLI::SqlReplyReader.new
    reader.continue?("SELECT *").should be_true
    reader.continue?("SELECT * FROM t;").should be_false
    reader.continue?("\\dt").should be_false
    reader.continue?("exit").should be_false
    reader.continue?("").should be_false

    p1 = String.build { |io| reader.prompt(io, reader.line_number, false) }
    p2 = String.build { |io| reader.prompt(io, reader.line_number + 1, false) }
    p1.should eq("colonnade> ")
    p2.should eq("       -> ")
  end

  it "executes meta-commands (\\help, \\dt, \\d, \\format, \\timing, \\load, \\q) and run_argv with zero leaks" do
    with_checked_pool do |pool|
      tmp_dir = File.tempname("colonnade_cli_spec")
      Dir.mkdir_p(tmp_dir)
      parquet_path = File.join(tmp_dir, "orders.parquet")
      csv_path = File.join(tmp_dir, "items.csv")
      qipc_path = File.join(tmp_dir, "metrics.qipc")
      ndjson_path = File.join(tmp_dir, "events.ndjson")
      jsonl_path = File.join(tmp_dir, "logs.jsonl")
      sql_file = File.join(tmp_dir, "query.sql")

      begin
        # Seed temporary Parquet, CSV, QIPC, and NDJSON/JSONL files using a checked-pool session
        seed_session = Colonnade::Session.new(Colonnade::RuntimeEnv.new(memory_pool: pool))
        orders_schema = Arrow::Schema.new([
          Arrow::Field.new("id", Arrow::DataType.int64, nullable: false),
          Arrow::Field.new("city", Arrow::DataType.utf8_view, nullable: false),
          Arrow::Field.new("price", Arrow::DataType.float64, nullable: false),
        ])
        seed_batch = Arrow::RecordBatch.new(orders_schema, [
          Arrow::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
          Arrow::Utf8ViewArray.from_values(["nyc", "sf", "nyc"], pool: pool),
          Arrow::Float64Array.from_values([12.5, 30.0, 17.5], pool: pool),
        ] of Arrow::ColumnArray)
        seed_tbl = seed_session.register_batches("seed", orders_schema, [seed_batch])
        begin
          seed_session.write_parquet(seed_session.table("seed"), parquet_path)
          seed_session.write_csv(seed_session.table("seed"), csv_path)
          seed_session.write_ipc(seed_session.table("seed"), qipc_path)
        ensure
          seed_tbl.release
        end

        ndjson_content = <<-JSONL
        {"id":1,"city":"nyc","price":12.5}
        {"id":2,"city":"sf","price":30.0}
        {"id":3,"city":"nyc","price":17.5}
        JSONL
        File.write(ndjson_path, ndjson_content + "\n")
        File.write(jsonl_path, ndjson_content + "\n")

        File.write(sql_file, "-- Test script\nSELECT city, SUM(price) AS total FROM orders GROUP BY city ORDER BY city ASC;\n")

        # 1. Interactive execute_input testing
        app_session = Colonnade::Session.new(Colonnade::RuntimeEnv.new(memory_pool: pool))
        buf = IO::Memory.new
        app = Colonnade::CLI::App.new(app_session, io: buf)

        app.execute_input("\\help").should be_true
        buf.to_s.should contain("\\dt")
        buf.clear

        app.execute_input("\\load #{parquet_path} as orders").should be_true
        buf.to_s.should contain("Loaded")
        buf.to_s.should contain("orders")
        buf.clear

        app.execute_input("\\load #{csv_path}").should be_true
        buf.to_s.should contain("items")
        buf.clear

        app.execute_input("\\load #{qipc_path} as metrics").should be_true
        buf.to_s.should contain("metrics")
        buf.clear

        app.execute_input("\\load #{ndjson_path} as events").should be_true
        buf.to_s.should contain("events")
        buf.clear

        app.execute_input("\\load #{jsonl_path}").should be_true
        buf.to_s.should contain("logs")
        buf.clear

        app.execute_input("\\dt").should be_true
        dt_out = buf.to_s
        dt_out.should contain("orders")
        dt_out.should contain("items")
        dt_out.should contain("metrics")
        dt_out.should contain("events")
        dt_out.should contain("logs")
        buf.clear

        app.execute_input("\\d orders").should be_true
        d_out = buf.to_s
        d_out.should contain("city")
        d_out.should contain("price")
        d_out.should contain("Int64")
        buf.clear

        app.execute_input("\\timing").should be_true
        app.timing?.should be_true
        buf.to_s.should contain("Timing is on.")
        buf.clear

        app.execute_input("\\format json").should be_true
        app.format.should eq(Colonnade::CLI::OutputFormat::Json)
        buf.clear

        app.execute_input("SELECT city, SUM(price) AS total FROM orders GROUP BY city ORDER BY total DESC;").should be_true
        lines = buf.to_s.lines
        # 2 NDJSON rows + 1 timing line
        lines.size.should eq(3)
        JSON.parse(lines[0])["total"].as_f.should eq(30.0)
        lines[2].should match(/^Time: \d+\.\d+ ms$/)
        buf.clear

        # Query loaded NDJSON table as well
        app.execute_input("SELECT city, SUM(price) AS total FROM events GROUP BY city ORDER BY city ASC;").should be_true
        ev_lines = buf.to_s.lines
        ev_lines.size.should eq(3)
        JSON.parse(ev_lines[0])["city"].as_s.should eq("nyc")
        JSON.parse(ev_lines[0])["total"].as_f.should eq(30.0)
        JSON.parse(ev_lines[1])["city"].as_s.should eq("sf")
        JSON.parse(ev_lines[1])["total"].as_f.should eq(30.0)
        buf.clear

        app.execute_input("\\q").should be_false
        app.execute_input("exit").should be_false

        # 2. CLI run_argv testing (--version, --help, --load + --format + --timing + -c, -f)
        cli_session = Colonnade::Session.new(Colonnade::RuntimeEnv.new(memory_pool: pool))
        cli_out = IO::Memory.new
        cli_app = Colonnade::CLI::App.new(cli_session, io: cli_out)

        cli_app.run_argv(["--version"], cli_out).should eq(0)
        cli_out.to_s.should contain("colonnade #{Colonnade::VERSION}")
        cli_out.clear

        cli_app.run_argv(["--help"], cli_out).should eq(0)
        cli_out.to_s.should contain("--format")
        cli_out.clear

        code = cli_app.run_argv([
          "--load", parquet_path,
          "--format", "csv",
          "--timing",
          "-c", "SELECT city, COUNT(*) AS cnt FROM orders GROUP BY city ORDER BY city ASC",
        ], cli_out)
        code.should eq(0)
        csv_lines = cli_out.to_s.lines
        csv_lines[0].should eq("city,cnt")
        csv_lines[1].should eq("nyc,2")
        csv_lines[2].should eq("sf,1")
        csv_lines[3].should match(/^Time: /)
        cli_out.clear

        # Execute script via -f
        code_f = cli_app.run_argv(["--format", "markdown", "-f", sql_file], cli_out)
        code_f.should eq(0)
        cli_out.to_s.should contain("| city")
        cli_out.to_s.should contain("nyc")
        cli_out.to_s.should contain("30.0")
        cli_out.clear

        # Invalid SQL returns exit code 1
        cli_app.run_argv(["-c", "SELECT * FROM no_such_table"], cli_out).should eq(1)
        cli_out.to_s.should contain("Error:")
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end
  end
end

describe "Colonnade::CLI::App.parallel_session" do
  it "defaults to one partition per core and lets \\set threads lower it" do
    io = IO::Memory.new
    session = Colonnade::CLI::App.parallel_session
    app = Colonnade::CLI::App.new(session, io: io, quiet: true)
    session.config.target_partitions.should eq(System.cpu_count)

    app.execute_input("\\set threads 1")
    # Planning uses the larger of these two.
    session.runtime_env.target_partitions.should eq(1)
    session.config.target_partitions.should eq(1)
    app.close
  end

  it "uses every core and returns the same rows as a single-partition session" do
    dir = File.tempname("colonnade_cli_parallel")
    Dir.mkdir_p(dir)
    begin
      path = File.join(dir, "t.csv")
      File.write(path, String.build { |io| io << "id,grp\n"; 20_000.times { |i| io << i << ',' << i % 7 << '\n' } })
      sql = "SELECT a.grp, COUNT(*) AS n, SUM(b.id) AS s FROM t a JOIN t b ON a.id = b.id GROUP BY a.grp ORDER BY grp;"

      outputs = [Colonnade::Session.new, Colonnade::CLI::App.parallel_session].map do |session|
        io = IO::Memory.new
        app = Colonnade::CLI::App.new(session, format: Colonnade::CLI::OutputFormat::Csv, io: io, quiet: true)
        app.execute_input("\\load #{path} as t")
        app.execute_input(sql)
        app.close
        io.to_s
      end

      outputs[1].should eq(outputs[0])
      outputs[0].lines.should contain("0,2858,#{(0...20_000).select(&.divisible_by?(7)).sum}")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
