require "./spec_helper"
require "compress/gzip"
require "file_utils"
require "json"

describe "Querious::CLI::SqlLexer" do
  it "splits SQL statements safely across comments, quotes, and dollar-quoting" do
    sql = <<-SQL
      -- leading comment with ; semicolon
      SELECT 'hello;world', 'it''s;ok', "col;name" /* block ; /* nested ; */ comment */;
      SELECT $$dollar;quoted;body$$, $tag$tagged;body;here$tag$ AS t;
      -- trailing comment only;
    SQL

    stmts = Querious::CLI::SqlLexer.split_sql_statements(sql)
    stmts.size.should eq(2)
    stmts[0].should contain("'hello;world'")
    stmts[0].should contain("'it''s;ok'")
    stmts[0].should contain(%("col;name"))
    stmts[1].should contain("$$dollar;quoted;body$$")
    stmts[1].should contain("$tag$tagged;body;here$tag$")
  end

  it "parses interleaved meta-commands and SQL in exact source order (both inline and multiline)" do
    inline = "SELECT 1; \\format csv; SELECT 2;"
    items = Querious::CLI::SqlLexer.parse_script_items(inline)
    items.should eq([
      {:sql, "SELECT 1"},
      {:meta, "\\format csv"},
      {:sql, "SELECT 2"},
    ])

    multiline = <<-SCRIPT
      -- Setup
      \\format table
      SELECT 'a;b';
      \\format csv
      SELECT 2;
      \\! echo hello; echo world
      \\q
    SCRIPT
    m_items = Querious::CLI::SqlLexer.parse_script_items(multiline)
    m_items.should eq([
      {:meta, "\\format table"},
      {:sql, "SELECT 'a;b'"},
      {:meta, "\\format csv"},
      {:sql, "SELECT 2"},
      {:meta, "\\! echo hello; echo world"},
      {:meta, "\\q"},
    ])
  end
end

describe "Querious::CLI::TableFormatter complex types & new formats" do
  it "formats List, Struct, Map, Dictionary, Decimal128, BinaryView, Interval, and Null arrays across all formats" do
    with_checked_pool do |pool|
      list_arr = Querious::Columnar::ListArray.from_int64_lists([[1_i64, 2_i64], nil], pool: pool)

      struct_children = [
        Querious::Columnar::Utf8ViewArray.from_values(["x", "y"], pool: pool),
        Querious::Columnar::Int64Array.from_values([10_i64, 20_i64], pool: pool),
      ] of Querious::Columnar::ColumnArray
      struct_arr = Querious::Columnar::StructArray.new(["k", "v"], struct_children)

      map_builder = Querious::Columnar::MapArrayBuilder.new(2, pool: pool)
      map_builder.append_map(2)
      map_builder.append_map(0)
      map_keys = Querious::Columnar::Utf8ViewArray.from_values(["a", "b"], pool: pool)
      map_vals = Querious::Columnar::Int64Array.from_values([1_i64, 2_i64], pool: pool)
      map_arr = map_builder.finish(map_keys, map_vals)

      raw_dict_src = Querious::Columnar::Utf8ViewArray.from_nullable(["east", nil], pool: pool)
      dict_arr = Querious::Columnar::DictionaryArray.encode(raw_dict_src, pool: pool)
      raw_dict_src.release

      dec_arr = Querious::Columnar::Decimal128Array.from_nullable(
        [12345_i128, nil],
        precision: 10,
        scale: 2,
        pool: pool,
      )
      bin_arr = Querious::Columnar::BinaryViewArray.from_nullable(
        [Bytes[0xde, 0xad, 0xbe, 0xef], nil],
        pool: pool,
      )
      intv_arr = Querious::Columnar::IntervalArray.from_month_day_nano(
        [Querious::Columnar::IntervalMonthDayNano.new(1, 2, 300_i64), nil],
        pool: pool,
      )
      null_arr = Querious::Columnar::NullColumnArray.new(2)

      schema = Querious::Columnar::Schema.new([
        Querious::Columnar::Field.new("nums", list_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("pair", struct_arr.data_type, nullable: false),
        Querious::Columnar::Field.new("meta", map_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("dict", dict_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("price", dec_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("raw", bin_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("span", intv_arr.data_type, nullable: true),
        Querious::Columnar::Field.new("empty", null_arr.data_type, nullable: true),
      ])

      batch = Querious::Columnar::RecordBatch.new(schema, [
        list_arr, struct_arr, map_arr, dict_arr, dec_arr, bin_arr, intv_arr, null_arr,
      ] of Querious::Columnar::ColumnArray)

      begin
        # Table
        tbl = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Table)
        tbl.should contain("[1, 2]")
        tbl.should contain("{k: x, v: 10}")
        tbl.should contain("{a: 1, b: 2}")
        tbl.should contain("east")
        tbl.should contain("123.45")
        tbl.should contain("0xdeadbeef")
        tbl.should contain("1m 2d 300ns")
        tbl.should contain("NULL")

        # Color Table
        ctbl = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Table, color: true)
        ctbl.should contain("\e[")
        ctbl.should contain("123.45")

        # Markdown
        md = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Markdown)
        md.should contain("[1, 2]")
        md.should contain("123.45")
        md.should contain("0xdeadbeef")

        # CSV
        csv = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Csv)
        csv.lines[0].should eq("nums,pair,meta,dict,price,raw,span,empty")
        csv.lines[1].should contain("\"[1, 2]\"")
        csv.lines[1].should contain("123.45")
        csv.lines[1].should contain("0xdeadbeef")

        # TSV
        tsv = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Tsv)
        tsv.lines[0].should eq("nums\tpair\tmeta\tdict\tprice\traw\tspan\tempty")
        tsv.lines[1].split('\t').should eq(["[1, 2]", "{k: x, v: 10}", "{a: 1, b: 2}", "east", "123.45", "0xdeadbeef", "1m 2d 300ns", ""])

        # NDJSON
        ndjson = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Json)
        row0 = JSON.parse(ndjson.lines[0])
        row0["nums"].as_a.map(&.as_i64).should eq([1_i64, 2_i64])
        row0["pair"]["k"].as_s.should eq("x")
        row0["pair"]["v"].as_i64.should eq(10_i64)
        row0["meta"]["a"].as_i64.should eq(1_i64)
        row0["meta"]["b"].as_i64.should eq(2_i64)
        row0["dict"].as_s.should eq("east")
        row0["price"].as_f.should eq(123.45)
        row0["raw"].as_s.should eq("0xdeadbeef")
        row0["span"].as_s.should eq("1m 2d 300ns")
        row0["empty"].raw.should be_nil

        # JSON Array & JSON Pretty
        jarr = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::JsonArray)
        JSON.parse(jarr).as_a.size.should eq(2)

        jpretty = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::JsonPretty)
        jpretty.lines.size.should be > 5
        JSON.parse(jpretty).as_a.size.should eq(2)

        # Expanded (\x)
        exp = Querious::CLI::TableFormatter.format(schema, [batch], Querious::CLI::OutputFormat::Expanded)
        exp.should contain("RECORD 1")
        exp.should contain("RECORD 2")
        exp.should contain("price │ 123.45")
        exp.should contain("(2 rows)")
      ensure
        batch.release
      end
    end
  end
end

describe "Querious::CLI::App datafusion-cli parity" do
  it "executes interleaved -f scripts, piped STDIN, positional files, --rc, and --maxrows streaming truncation" do
    with_checked_pool do |pool|
      tmp_dir = File.tempname("querious_cli_parity")
      Dir.mkdir_p(tmp_dir)
      interleaved_sql = File.join(tmp_dir, "interleaved.sql")
      rc_file = File.join(tmp_dir, "init.rc")
      pos_file = File.join(tmp_dir, "pos.sql")
      redir_out = File.join(tmp_dir, "redirected.csv")
      hist_file = File.join(tmp_dir, "history")

      begin
        # 1. Interleaved inline `-f` script: query 1 as Table, query 2 as CSV!
        File.write(interleaved_sql, "SELECT 1 AS a; \\format csv; SELECT 2 AS b;\n")

        session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
        out_io = IO::Memory.new
        app = Querious::CLI::App.new(session, io: out_io, history_file: hist_file)

        code = app.run_argv(["--quiet", "-f", interleaved_sql], out_io)
        code.should eq(0)
        text = out_io.to_s
        # First query rendered as box table
        text.should contain("┌───┐")
        text.should contain("│ 1 │")
        # Second query rendered as CSV
        text.should contain("b\n2\n")
        out_io.clear

        # 2. Non-TTY piped STDIN batch mode
        stdin_pipe = IO::Memory.new("\\format tsv\nSELECT 10 AS x, 20 AS y;\n")
        code_stdin = app.run_argv(["--quiet"], out_io, input: stdin_pipe)
        code_stdin.should eq(0)
        out_io.to_s.lines.should eq(["x\ty", "10\t20"])
        out_io.clear

        # 3. CLI flags: --memory-limit, --batch-size, --threads, --maxrows, --rc, positional .sql file
        File.write(rc_file, "\\format csv\n")
        File.write(pos_file, "SELECT id FROM nums ORDER BY id ASC;\n")

        nums_schema = Querious::Columnar::Schema.new([
          Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
        ])
        b1 = Querious::Columnar::RecordBatch.new(nums_schema, [
          Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
        ] of Querious::Columnar::ColumnArray)
        b2 = Querious::Columnar::RecordBatch.new(nums_schema, [
          Querious::Columnar::Int64Array.from_values([4_i64, 5_i64, 6_i64], pool: pool),
        ] of Querious::Columnar::ColumnArray)
        nums_tbl = session.register_batches("nums", nums_schema, [b1, b2])

        begin
          code_flags = app.run_argv([
            "--quiet",
            "-m", "256m",
            "-b", "2",
            "--threads", "2",
            "--maxrows", "4",
            "--rc", rc_file,
            pos_file,
          ], out_io)
          code_flags.should eq(0)
          session.config.memory_limit_bytes.should eq(256_i64 * 1024 * 1024)
          session.config.batch_size.should eq(2)
          session.config.target_partitions.should eq(2)
          app.max_rows.should eq(4_i64)
          out_io.to_s.lines.should eq(["id", "1", "2", "3", "4"])
          out_io.clear

          # Verify table mode displays truncation indicator when maxrows truncates
          app.execute_input("\\format table", out_io).should be_true
          app.execute_input("SELECT id FROM nums ORDER BY id ASC;", out_io).should be_true
          out_io.to_s.should contain("(4 rows, truncated)")
          out_io.clear

          # 4. REPL meta-commands: \x, \set, \maxrows, \o, \i, \df, \l, \!, \s
          app.execute_input("\\maxrows 0", out_io).should be_true
          app.max_rows.should eq(0_i64)

          app.execute_input("\\x", out_io).should be_true
          app.format.should eq(Querious::CLI::OutputFormat::Expanded)
          app.execute_input("SELECT id FROM nums WHERE id = 1;", out_io).should be_true
          out_io.to_s.should contain("RECORD 1")
          out_io.to_s.should contain("id │ 1")
          out_io.clear

          app.execute_input("\\x off", out_io).should be_true
          app.format.should eq(Querious::CLI::OutputFormat::Table)

          app.execute_input("\\set batch_size 1024", out_io).should be_true
          session.config.batch_size.should eq(1024)
          app.execute_input("\\set batch_size", out_io).should be_true
          out_io.to_s.should contain("batch_size = 1024")
          out_io.clear

          app.execute_input("\\df upper", out_io).should be_true
          out_io.to_s.should contain("upper")
          out_io.clear

          app.execute_input("\\l", out_io).should be_true
          out_io.to_s.should contain("querious")
          out_io.to_s.should contain("public")
          out_io.clear

          # \o redirect to file and reset back to stdout
          app.execute_input("\\format csv", out_io).should be_true
          app.execute_input("\\o #{redir_out}", out_io).should be_true
          app.execute_input("SELECT id FROM nums WHERE id <= 2 ORDER BY id ASC;", out_io).should be_true
          app.execute_input("\\o", out_io).should be_true
          File.read(redir_out).lines.should eq(["id", "1", "2"])

          # \i include script
          app.execute_input("\\i #{pos_file}", out_io).should be_true
          out_io.to_s.lines.should eq(["id", "1", "2", "3", "4", "5", "6"])
          out_io.clear

          # \! shell escape
          app.execute_input("\\! echo querious_shell_ok", out_io).should be_true
          out_io.to_s.should contain("querious_shell_ok")
          out_io.clear

          # Persistent history load/save + cap + \s
          app.record_history("SELECT 1;")
          app.record_history("SELECT\n  2;")
          app.save_history

          app2 = Querious::CLI::App.new(Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool)), io: out_io, history_file: hist_file)
          app2.load_history
          app2.history.should eq(["SELECT 1;", "SELECT\n  2;"])
          app2.execute_input("\\s", out_io).should be_true
          out_io.to_s.should contain("1  SELECT 1;")
          out_io.to_s.should contain("2  SELECT   2;")
          out_io.clear
        ensure
          nums_tbl.release
        end
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end
  end

  it "supports direct file querying ('file.parquet', .vortex, .tsv, .csv.gz), --data-path, and S3/HTTP object store registration" do
    with_checked_pool do |pool|
      tmp_dir = File.tempname("querious_cli_direct")
      Dir.mkdir_p(tmp_dir)
      parquet_path = File.join(tmp_dir, "orders.parquet")
      vortex_path = File.join(tmp_dir, "orders.vortex")
      tsv_path = File.join(tmp_dir, "items.tsv")
      csv_gz_path = File.join(tmp_dir, "cities.csv.gz")

      begin
        # Seed Parquet and Vortex files
        seed_session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
        schema = Querious::Columnar::Schema.new([
          Querious::Columnar::Field.new("id", Querious::Columnar::DataType.int64, nullable: false),
          Querious::Columnar::Field.new("city", Querious::Columnar::DataType.utf8_view, nullable: false),
          Querious::Columnar::Field.new("price", Querious::Columnar::DataType.float64, nullable: false),
        ])
        batch = Querious::Columnar::RecordBatch.new(schema, [
          Querious::Columnar::Int64Array.from_values([1_i64, 2_i64, 3_i64], pool: pool),
          Querious::Columnar::Utf8ViewArray.from_values(["nyc", "sf", "nyc"], pool: pool),
          Querious::Columnar::Float64Array.from_values([10.0, 25.0, 15.0], pool: pool),
        ] of Querious::Columnar::ColumnArray)
        seed_tbl = seed_session.register_batches("seed", schema, [batch])
        begin
          seed_session.write_parquet(seed_session.table("seed"), parquet_path)
          seed_session.write_vortex(seed_session.table("seed"), vortex_path)
        ensure
          seed_tbl.release
        end

        File.write(tsv_path, "id\ttag\n1\talpha\n2\tbeta\n")
        File.open(csv_gz_path, "wb") do |f|
          Compress::Gzip::Writer.open(f) do |gz|
            gz.print("city,country\nnyc,USA\nsf,USA\n")
          end
        end

        cli_session = Querious::Session.new(Querious::RuntimeEnv.new(memory_pool: pool))
        out_io = IO::Memory.new
        app = Querious::CLI::App.new(cli_session, io: out_io)

        # Verify http://, https://, and s3:// object stores are registered
        cli_session.object_stores.resolve("http://example.com/a.parquet")[0].should be_a(Querious::CLI::UriSchemeHttpStore)
        cli_session.object_stores.resolve("https://example.com/a.parquet")[0].should be_a(Querious::CLI::UriSchemeHttpStore)
        cli_session.object_stores.resolve("s3://my-bucket/a.parquet")[0].should be_a(Querious::CLI::S3UriRouterStore)

        # Direct Parquet query via full path
        code = app.run_argv([
          "--quiet",
          "-F", "csv",
          "-c", "SELECT city, SUM(price) AS total FROM '#{parquet_path}' GROUP BY city ORDER BY city ASC",
        ], out_io)
        code.should eq(0)
        out_io.to_s.lines.should eq(["city,total", "nyc,25.0", "sf,25.0"])
        out_io.clear

        # Ephemeral direct-file table must NOT leak into catalog!
        cli_session.default_catalog.schema?("public").not_nil!.table_names.should be_empty

        # Direct Vortex + TSV JOIN using -p / --data-path relative paths!
        code2 = app.run_argv([
          "--quiet",
          "-p", tmp_dir,
          "-F", "csv",
          "-c", "SELECT o.id, o.city, i.tag FROM 'orders.vortex' o JOIN 'items.tsv' i ON o.id = i.id ORDER BY o.id ASC",
        ], out_io)
        code2.should eq(0)
        out_io.to_s.lines.should eq(["id,city,tag", "1,nyc,alpha", "2,sf,beta"])
        out_io.clear

        # Direct compressed .csv.gz query via --data-path
        code3 = app.run_argv([
          "--quiet",
          "-p", tmp_dir,
          "-F", "csv",
          "-c", "SELECT city, country FROM 'cities.csv.gz' ORDER BY city ASC",
        ], out_io)
        code3.should eq(0)
        out_io.to_s.lines.should eq(["city,country", "nyc,USA", "sf,USA"])
        out_io.clear
      ensure
        FileUtils.rm_rf(tmp_dir)
      end
    end
  end

  it "parses human-readable --memory-limit sizes accurately" do
    Querious::CLI::App.parse_memory_limit("512m").should eq(512_i64 * 1024 * 1024)
    Querious::CLI::App.parse_memory_limit("2g").should eq(2_i64 * 1024 * 1024 * 1024)
    Querious::CLI::App.parse_memory_limit("64k").should eq(64_i64 * 1024)
    Querious::CLI::App.parse_memory_limit("1048576").should eq(1_048_576_i64)
    expect_raises(ArgumentError) { Querious::CLI::App.parse_memory_limit("bogus") }
  end
end
