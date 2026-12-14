require "reply"
require "./formatter"
require "querious-engine"
require "querious-parquet"
require "querious-connectors"

module Querious
  module CLI
    # Interactive multiline SQL & meta-command reader backed by `I3oris/reply`.
    #
    # - Displays `querious> ` on the primary prompt and `       -> ` on continuation lines.
    # - Continues multiline input until a SQL statement terminates with `;`
    #   (while executing `\` meta-commands, `exit`, and `quit` immediately).
    # - Provides tab-completion for SQL keywords, meta-commands, and registered tables.
    class SqlReplyReader < Reply::Reader
      SQL_KEYWORDS = [
        "SELECT", "FROM", "WHERE", "GROUP BY", "HAVING", "ORDER BY", "LIMIT",
        "OFFSET", "JOIN", "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN",
        "ON", "AS", "AND", "OR", "NOT", "IN", "IS", "NULL", "TRUE", "FALSE",
        "CASE", "WHEN", "THEN", "ELSE", "END", "CAST", "DISTINCT", "WITH",
        "EXPLAIN", "EMIT CHANGES", "SUM", "COUNT", "AVG", "MIN", "MAX",
        "OVER", "PARTITION BY", "ROW_NUMBER", "RANK", "DENSE_RANK",
        "\\help", "\\dt", "\\d", "\\timing", "\\format", "\\load", "\\q",
      ]

      @session : Session?

      def initialize(@session : Session? = nil)
        super()
      end

      def prompt(io : IO, line_number : Int32, color : Bool)
        if line_number == @line_number
          io << "querious> "
        else
          io << "       -> "
        end
      end

      def continue?(expression : String) : Bool
        trimmed = expression.strip
        return false if trimmed.empty?
        return false if trimmed.starts_with?('\\')
        lower = trimmed.downcase
        return false if lower == "exit" || lower == "quit"
        !trimmed.ends_with?(';')
      end

      def save_in_history?(expression : String) : Bool
        !expression.blank?
      end

      def auto_complete(current_word : String, expression_before : String)
        return "", [] of String if current_word.empty?

        upper = current_word.upcase
        lower = current_word.downcase
        candidates = [] of String

        SQL_KEYWORDS.each do |kw|
          if kw.starts_with?('\\')
            candidates << kw if kw.starts_with?(lower)
          elsif kw.starts_with?(upper)
            candidates << kw
          end
        end

        if sess = @session
          sess.default_catalog.schema_names.each do |sch_name|
            if sch = sess.default_catalog.schema?(sch_name)
              sch.table_names.each do |tname|
                candidates << tname if tname.downcase.starts_with?(lower)
              end
            end
          end
        end

        candidates.uniq!.sort!
        {"SQL", candidates}
      end
    end

    # Interactive & batch CLI application for Querious.
    #
    # Accepts an explicit `IO` (default `STDOUT`) so every meta-command,
    # query execution, and CLI flag can be tested deterministically without a TTY.
    class App
      getter session : Session
      property format : OutputFormat
      property? timing : Bool
      property io : IO

      def initialize(
        @session : Session = Session.new,
        @format : OutputFormat = OutputFormat::Table,
        @timing : Bool = false,
        @io : IO = STDOUT,
      )
      end

      # Executes a single REPL input line (meta-command or SQL statement(s)).
      # Returns `false` when the user requests exit (`\q`, `exit`, `quit`),
      # and `true` otherwise.
      def execute_input(
        line : String,
        io : IO = @io,
        raise_on_error : Bool = false,
      ) : Bool
        trimmed = line.strip
        return true if trimmed.empty?

        lower = trimmed.rstrip(';').strip.downcase
        return false if trimmed == "\\q" || lower == "exit" || lower == "quit"

        if trimmed.starts_with?('\\')
          return execute_meta_command(trimmed, io, raise_on_error)
        end

        statements = split_sql_statements(trimmed)
        statements.each do |stmt|
          execute_sql(stmt, io)
        end
        true
      rescue ex
        raise ex if raise_on_error
        io << "Error: " << (ex.message || ex.class.name) << '\n'
        true
      end

      # Runs the interactive multiline REPL using `SqlReplyReader`.
      def run_repl(io : IO = @io) : Nil
        io << "Querious v" << Querious::VERSION << " — Interactive SQL & Streaming REPL\n"
        io << "Type \\help for commands, or \\q to quit.\n"

        reader = SqlReplyReader.new(@session)
        reader.output = io
        reader.read_loop do |expr|
          break unless execute_input(expr, io)
        end
      end

      # Parses CLI arguments and executes commands, files, or the interactive REPL.
      # Returns process exit status (`0` on success, `1` on error).
      def run_argv(args : Array(String), io : IO = @io) : Int32
        commands = [] of String
        files = [] of String
        loads = [] of String
        idx = 0

        while idx < args.size
          arg = args[idx]
          case arg
          when "-h", "--help"
            write_cli_help(io)
            return 0
          when "-v", "--version"
            io << "querious " << Querious::VERSION << '\n'
            return 0
          when "-t", "--timing"
            @timing = true
            idx += 1
          when "-c", "--command"
            idx += 1
            if idx >= args.size
              io << "Error: #{arg} requires a SQL argument\n"
              return 1
            end
            commands << args[idx]
            idx += 1
          when "-f", "--file"
            idx += 1
            if idx >= args.size
              io << "Error: #{arg} requires a file path argument\n"
              return 1
            end
            files << args[idx]
            idx += 1
          when "-F", "--format"
            idx += 1
            if idx >= args.size
              io << "Error: #{arg} requires a format argument (table|markdown|csv|json)\n"
              return 1
            end
            unless set_format_from_string(args[idx], io)
              return 1
            end
            idx += 1
          when "-l", "--load"
            idx += 1
            if idx >= args.size
              io << "Error: #{arg} requires a file path argument\n"
              return 1
            end
            loads << args[idx]
            idx += 1
          else
            if arg.starts_with?("--command=")
              commands << arg.lchop("--command=")
              idx += 1
            elsif arg.starts_with?("--file=")
              files << arg.lchop("--file=")
              idx += 1
            elsif arg.starts_with?("--format=")
              unless set_format_from_string(arg.lchop("--format="), io)
                return 1
              end
              idx += 1
            elsif arg.starts_with?("--load=")
              loads << arg.lchop("--load=")
              idx += 1
            else
              io << "Error: Unknown argument #{arg.inspect}\n"
              return 1
            end
          end
        end

        begin
          loads.each do |spec|
            load_cli_spec(spec)
          end

          if commands.empty? && files.empty?
            run_repl(io)
            return 0
          end

          files.each do |path|
            content = File.read(path)
            content.each_line do |line|
              t = line.strip
              next if t.empty? || t.starts_with?("--")
              if t.starts_with?('\\')
                return 0 unless execute_input(t, io, raise_on_error: true)
              end
            end
            # Execute SQL portions (ignoring comment and meta-command lines)
            sql_lines = content.lines.reject do |l|
              s = l.strip
              s.empty? || s.starts_with?("--") || s.starts_with?('\\')
            end
            sql_body = sql_lines.join('\n').strip
            unless sql_body.empty?
              split_sql_statements(sql_body).each do |stmt|
                execute_sql(stmt, io)
              end
            end
          end

          commands.each do |cmd|
            unless execute_input(cmd, io, raise_on_error: true)
              return 0
            end
          end

          0
        rescue ex
          io << "Error: " << (ex.message || ex.class.name) << '\n'
          1
        end
      end

      # ------------------------------------------------------------------
      # Meta-Command Handlers
      # ------------------------------------------------------------------

      private def execute_meta_command(cmd : String, io : IO, raise_on_error : Bool) : Bool
        parts = cmd.split(/\s+/, 2)
        op = parts[0].downcase
        rest = (parts[1]? || "").strip

        case op
        when "\\help", "\\?"
          write_repl_help(io)
        when "\\dt"
          list_tables(io)
        when "\\d"
          if rest.empty?
            list_tables(io)
          else
            describe_table(rest.rstrip(';').strip, io)
          end
        when "\\timing"
          case rest.downcase
          when ""
            @timing = !@timing
          when "on", "true", "1"
            @timing = true
          when "off", "false", "0"
            @timing = false
          else
            msg = "Usage: \\timing [on|off]"
            raise Error.new(msg) if raise_on_error
            io << msg << '\n'
            return true
          end
          io << "Timing is " << (@timing ? "on" : "off") << ".\n"
        when "\\format"
          if rest.empty?
            io << "Current output format: " << @format << '\n'
          else
            if fmt = OutputFormat.parse?(rest)
              @format = fmt
              io << "Output format set to " << @format << ".\n"
            else
              msg = "Unknown output format #{rest.inspect}. Expected one of: table, markdown, csv, json"
              raise Error.new(msg) if raise_on_error
              io << "Error: " << msg << '\n'
            end
          end
        when "\\load"
          handle_load_command(rest, io)
        when "\\q"
          return false
        else
          msg = "Unknown command #{op.inspect}. Type \\help for available commands."
          raise Error.new(msg) if raise_on_error
          io << "Error: " << msg << '\n'
        end

        true
      end

      private def list_tables(io : IO) : Nil
        rows = [] of Array(String)
        cat = @session.default_catalog
        cat.schema_names.sort!.each do |sch_name|
          sch = cat.schema?(sch_name)
          next unless sch
          sch.table_names.sort!.each do |tname|
            provider = sch.table?(tname)
            next unless provider
            rows << [
              sch_name,
              tname,
              provider.boundedness.to_s,
              provider.schema.size.to_s,
            ]
          end
        end

        if rows.empty?
          io << "No tables registered.\n"
        else
          TableFormatter.write_rows(
            ["schema", "table", "mode", "columns"],
            rows,
            io,
            @format,
            right_aligned: [false, false, false, true],
          )
        end
      end

      private def describe_table(table_name : String, io : IO) : Nil
        provider = @session.resolve_table(TableReference.parse(table_name))
        rows = provider.schema.fields.map do |field|
          [
            field.name,
            field.data_type.to_s,
            field.nullable? ? "YES" : "NO",
          ]
        end

        TableFormatter.write_rows(
          ["column", "type", "nullable"],
          rows,
          io,
          @format,
          right_aligned: [false, false, false],
        )
      end

      private def handle_load_command(args : String, io : IO) : Nil
        if args.empty?
          raise Error.new("Usage: \\load <path> [as <table_name>]")
        end

        path, table_name = parse_load_args(args)
        tname = table_name || derive_table_name(path)
        col_count = register_file_table(path, tname)
        io << "Loaded " << path << " as table " << tname.inspect << " (" << col_count << " columns).\n"
      end

      private def load_cli_spec(spec : String) : Nil
        if eq_idx = spec.index('=')
          tname = spec[0...eq_idx].strip
          path = spec[(eq_idx + 1)..].strip
          tname = derive_table_name(path) if tname.empty?
          register_file_table(path, tname)
        else
          path = spec.strip
          register_file_table(path, derive_table_name(path))
        end
      end

      private def parse_load_args(raw : String) : {String, String?}
        str = raw.rstrip(';').strip
        path = ""
        rest = ""

        if str.starts_with?('"') || str.starts_with?('\'')
          quote = str[0]
          close = str.index(quote, 1) || raise Error.new("Unterminated quote in \\load path")
          path = str[1...close]
          rest = str[(close + 1)..].strip
        else
          parts = str.split(/\s+/, 2)
          path = parts[0]
          rest = (parts[1]? || "").strip
        end

        table_name : String? = nil
        unless rest.empty?
          rest_parts = rest.split(/\s+/, 2)
          if rest_parts[0].downcase == "as"
            tname = (rest_parts[1]? || "").strip
            raise Error.new("Expected table name after AS in \\load") if tname.empty?
            table_name = unquote_ident(tname)
          else
            table_name = unquote_ident(rest)
          end
        end

        {path, table_name}
      end

      private def unquote_ident(s : String) : String
        if (s.starts_with?('"') && s.ends_with?('"')) || (s.starts_with?('\'') && s.ends_with?('\''))
          s[1...-1]
        else
          s
        end
      end

      private def derive_table_name(path : String) : String
        # Strip URI scheme if present (e.g. mem://foo/bar.parquet -> bar)
        clean = if idx = path.index("://")
                  path[(idx + 3)..]
                else
                  path
                end
        ext = File.extname(clean)
        base = File.basename(clean, ext)
        sanitized = base.gsub(/[^A-Za-z0-9_]/, "_")
        sanitized.empty? ? "table_data" : sanitized
      end

      private def register_file_table(path : String, table_name : String) : Int32
        ext = File.extname(path).downcase
        provider : TableProvider = case ext
        when ".parquet", ".pq"
          @session.register_parquet(table_name, path)
        when ".csv"
          @session.register_csv(table_name, path)
        when ".qipc", ".ipc", ".arrow"
          @session.register_ipc(table_name, path)
        when ".ndjson", ".jsonl"
          @session.register_ndjson(table_name, path)
        else
          raise UnsupportedError.new(
            "Unsupported file extension #{ext.inspect} for #{path.inspect} (supported: .parquet, .csv, .qipc, .ndjson)"
          )
        end
        provider.schema.size
      end

      # ------------------------------------------------------------------
      # SQL Execution
      # ------------------------------------------------------------------

      private def execute_sql(sql : String, io : IO) : Nil
        t0 = Time.instant
        plan = @session.sql(sql)
        stream = @session.execute_stream(plan)
        batches = stream.collect_batches
        begin
          TableFormatter.write(stream.schema, batches, io, @format)
        ensure
          batches.each(&.release)
        end

        if @timing
          elapsed_ms = (Time.instant - t0).total_milliseconds
          io << "Time: " << sprintf("%.2f", elapsed_ms) << " ms\n"
        end
      end

      private def split_sql_statements(input : String) : Array(String)
        stmts = [] of String
        buf = IO::Memory.new
        in_single = false
        in_double = false
        i = 0

        while i < input.size
          ch = input[i]
          if ch == '\'' && !in_double
            in_single = !in_single
            buf << ch
          elsif ch == '"' && !in_single
            in_double = !in_double
            buf << ch
          elsif ch == ';' && !in_single && !in_double
            stmt = buf.to_s.strip
            stmts << stmt unless stmt.empty?
            buf.clear
          else
            buf << ch
          end
          i += 1
        end

        tail = buf.to_s.strip
        stmts << tail unless tail.empty?
        stmts
      end

      private def set_format_from_string(raw : String, io : IO) : Bool
        if fmt = OutputFormat.parse?(raw)
          @format = fmt
          true
        else
          io << "Error: Unknown output format " << raw.inspect << " (expected: table, markdown, csv, json)\n"
          false
        end
      end

      private def write_repl_help(io : IO) : Nil
        io << <<-HELP
        Querious REPL Commands:
          \\help, \\?                      Show this help message
          \\dt                            List registered tables across schemas
          \\d <table>                     Describe table columns, types, and nullability
          \\timing [on|off]               Toggle query execution timing display
          \\format <table|markdown|csv|json>
                                         Set tabular output format
          \\load <path> [as <table_name>]
                                         Load .parquet, .csv, .qipc, or .ndjson file as a table
          \\q, exit, quit                 Exit the REPL
        HELP
        io << '\n'
      end

      private def write_cli_help(io : IO) : Nil
        io << <<-HELP
        Usage: querious [options]

        Options:
          -c, --command <sql>            Execute SQL command and exit
          -f, --file <path>              Execute SQL script file and exit
          -l, --load <[name=]path>       Preload a .parquet, .csv, .qipc, or .ndjson table
          -F, --format <fmt>             Output format: table, markdown, csv, json
          -t, --timing                   Show query execution time in milliseconds
          -v, --version                  Print version and exit
          -h, --help                     Show this help message and exit
        HELP
        io << '\n'
      end
    end
  end
end
