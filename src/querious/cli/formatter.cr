require "json"
require "querious-engine"

module Querious
  module CLI
    # Supported tabular rendering formats for CLI and REPL output.
    enum OutputFormat
      Table
      Markdown
      Csv
      Json

      def self.parse?(name : String) : OutputFormat?
        case name.strip.downcase
        when "table", "box"   then Table
        when "markdown", "md" then Markdown
        when "csv"            then Csv
        when "json", "ndjson" then Json
        else                       nil
        end
      end

      def to_s(io : IO) : Nil
        case self
        when Table    then io << "table"
        when Markdown then io << "markdown"
        when Csv      then io << "csv"
        when Json     then io << "json"
        end
      end
    end

    # Pure-Crystal columnar result formatter for `Schema` + `Array(RecordBatch)`
    # and live `MaterializedView` snapshots.
    module TableFormatter
      extend self

      NULL_DISPLAY = "NULL"

      # Formats `batches` according to `format` and returns the rendered string.
      def format(
        schema : Columnar::Schema,
        batches : Array(Columnar::RecordBatch),
        format : OutputFormat = OutputFormat::Table,
      ) : String
        String.build do |io|
          write(schema, batches, io, format)
        end
      end

      # Writes formatted `batches` to `io` and returns the total logical row count.
      def write(
        schema : Columnar::Schema,
        batches : Array(Columnar::RecordBatch),
        io : IO,
        format : OutputFormat = OutputFormat::Table,
      ) : Int64
        case format
        when .csv?
          write_csv_batches(schema, batches, io)
        when .json?
          write_json_batches(schema, batches, io)
        when .markdown?, .table?
          rows = extract_display_rows(schema, batches)
          right_aligned = schema.fields.map(&.data_type.numeric?)
          headers = schema.column_names
          if format.table?
            write_box_table(headers, rows, right_aligned, io)
          else
            write_markdown_table(headers, rows, right_aligned, io)
          end
          rows.size.to_i64
        else
          0_i64
        end
      end

      # Formats pre-materialized string rows (e.g. `\dt` or `\d <table>` metadata).
      def write_rows(
        headers : Array(String),
        rows : Array(Array(String)),
        io : IO,
        format : OutputFormat = OutputFormat::Table,
        right_aligned : Array(Bool)? = nil,
      ) : Int64
        align = right_aligned || Array(Bool).new(headers.size, false)
        case format
        when .table?
          write_box_table(headers, rows, align, io)
        when .markdown?
          write_markdown_table(headers, rows, align, io)
        when .csv?
          write_csv_row(headers, io)
          rows.each { |r| write_csv_row(r, io) }
        when .json?
          rows.each do |row|
            JSON.build(io) do |json|
              json.object do
                headers.each_with_index do |h, idx|
                  json.field(h, row[idx])
                end
              end
            end
            io << '\n'
          end
        end
        rows.size.to_i64
      end

      # Renders a live `EMIT CHANGES` `MaterializedView` snapshot to `io`,
      # optionally clearing the terminal screen for live TUI updates.
      def render_materialized_view(
        view : MaterializedView,
        io : IO,
        clear_screen : Bool = false,
        format : OutputFormat = OutputFormat::Table,
      ) : Nil
        io << "\e[2J\e[H" if clear_screen

        schema = view.schema
        active_rows = view.rows
        headers = schema.column_names
        right_aligned = schema.fields.map(&.data_type.numeric?)

        case format
        when .json?
          active_rows.each do |row_hash|
            JSON.build(io) do |json|
              json.object do
                schema.fields.each do |field|
                  write_json_scalar(json, field.name, row_hash[field.name]?, field.data_type)
                end
              end
            end
            io << '\n'
          end
        when .csv?
          write_csv_row(headers, io)
          active_rows.each do |row_hash|
            vals = schema.fields.map do |field|
              raw = row_hash[field.name]?
              raw.nil? ? "" : format_scalar_value(raw, field.data_type)
            end
            write_csv_row(vals, io)
          end
        when .markdown?, .table?
          str_rows = active_rows.map do |row_hash|
            schema.fields.map do |field|
              raw = row_hash[field.name]?
              raw.nil? ? NULL_DISPLAY : format_scalar_value(raw, field.data_type)
            end
          end
          if format.table?
            write_box_table(headers, str_rows, right_aligned, io)
          else
            write_markdown_table(headers, str_rows, right_aligned, io)
          end
        end
      end

      # ------------------------------------------------------------------
      # Box-Drawing Table Rendering
      # ------------------------------------------------------------------

      private def write_box_table(
        headers : Array(String),
        rows : Array(Array(String)),
        right_aligned : Array(Bool),
        io : IO,
      ) : Nil
        if headers.empty?
          io << "(0 columns, " << rows.size << (rows.size == 1 ? " row)\n" : " rows)\n")
          return
        end

        widths = compute_widths(headers, rows)

        # Top border
        write_horizontal_rule(io, widths, '┌', '┬', '┐')

        # Header row
        io << '│'
        headers.each_with_index do |h, idx|
          io << ' '
          write_padded(io, h, widths[idx], right_align: false)
          io << " │"
        end
        io << '\n'

        # Header separator
        write_horizontal_rule(io, widths, '├', '┼', '┤')

        # Data rows
        rows.each do |row|
          io << '│'
          widths.each_with_index do |w, idx|
            val = row[idx]? || NULL_DISPLAY
            io << ' '
            write_padded(io, val, w, right_align: right_aligned[idx]? || false)
            io << " │"
          end
          io << '\n'
        end

        # Bottom border
        write_horizontal_rule(io, widths, '└', '┴', '┘')
        io << '(' << rows.size << (rows.size == 1 ? " row)\n" : " rows)\n")
      end

      private def write_horizontal_rule(
        io : IO,
        widths : Array(Int32),
        left : Char,
        mid : Char,
        right : Char,
      ) : Nil
        io << left
        widths.each_with_index do |w, idx|
          io << mid if idx > 0
          (w + 2).times { io << '─' }
        end
        io << right << '\n'
      end

      private def write_padded(io : IO, text : String, width : Int32, right_align : Bool) : Nil
        pad = width - text.size
        if pad <= 0
          io << text
        elsif right_align
          pad.times { io << ' ' }
          io << text
        else
          io << text
          pad.times { io << ' ' }
        end
      end

      # ------------------------------------------------------------------
      # Markdown Pipe Table Rendering
      # ------------------------------------------------------------------

      private def write_markdown_table(
        headers : Array(String),
        rows : Array(Array(String)),
        right_aligned : Array(Bool),
        io : IO,
      ) : Nil
        return if headers.empty?

        escaped_headers = headers.map { |h| escape_markdown(h) }
        escaped_rows = rows.map { |r| r.map { |cell| escape_markdown(cell) } }
        widths = compute_widths(escaped_headers, escaped_rows)
        widths.map! { |w| Math.max(w, 3) }

        # Header
        io << '|'
        escaped_headers.each_with_index do |h, idx|
          io << ' '
          write_padded(io, h, widths[idx], right_align: false)
          io << " |"
        end
        io << '\n'

        # Alignment rule
        io << '|'
        widths.each_with_index do |w, idx|
          io << ' '
          if right_aligned[idx]?
            (w - 1).times { io << '-' }
            io << ':'
          else
            w.times { io << '-' }
          end
          io << " |"
        end
        io << '\n'

        # Rows
        escaped_rows.each do |row|
          io << '|'
          widths.each_with_index do |w, idx|
            val = row[idx]? || NULL_DISPLAY
            io << ' '
            write_padded(io, val, w, right_align: right_aligned[idx]? || false)
            io << " |"
          end
          io << '\n'
        end
      end

      private def escape_markdown(text : String) : String
        text.gsub('|', "\\|").gsub('\n', ' ').gsub('\r', "")
      end

      # ------------------------------------------------------------------
      # RFC 4180 CSV Rendering
      # ------------------------------------------------------------------

      private def write_csv_batches(
        schema : Columnar::Schema,
        batches : Array(Columnar::RecordBatch),
        io : IO,
      ) : Int64
        write_csv_row(schema.column_names, io)
        count = 0_i64
        row_buf = Array(String).new(schema.size, "")

        each_batch_row(batches) do |batch, r|
          schema.fields.each_with_index do |field, c|
            col = batch[c]
            row_buf[c] = col.null?(r) ? "" : format_cell(col, r, field.data_type)
          end
          write_csv_row(row_buf, io)
          count += 1
        end
        count
      end

      private def write_csv_row(cells : Array(String), io : IO) : Nil
        cells.each_with_index do |cell, idx|
          io << ',' if idx > 0
          if needs_csv_quoting?(cell)
            io << '"'
            cell.each_char do |ch|
              if ch == '"'
                io << "\"\""
              else
                io << ch
              end
            end
            io << '"'
          else
            io << cell
          end
        end
        io << '\n'
      end

      private def needs_csv_quoting?(value : String) : Bool
        value.each_char do |ch|
          return true if ch == ',' || ch == '"' || ch == '\n' || ch == '\r'
        end
        false
      end

      # ------------------------------------------------------------------
      # NDJSON Rendering
      # ------------------------------------------------------------------

      private def write_json_batches(
        schema : Columnar::Schema,
        batches : Array(Columnar::RecordBatch),
        io : IO,
      ) : Int64
        count = 0_i64
        each_batch_row(batches) do |batch, r|
          JSON.build(io) do |json|
            json.object do
              schema.fields.each_with_index do |field, c|
                write_json_cell(json, field.name, batch[c], r, field.data_type)
              end
            end
          end
          io << '\n'
          count += 1
        end
        count
      end

      private def write_json_cell(
        json : JSON::Builder,
        name : String,
        col : Columnar::ColumnArray,
        r : Int32,
        data_type : Columnar::DataType,
      ) : Nil
        if col.is_a?(Columnar::ConstantArray)
          write_json_cell(json, name, col.value, 0, data_type)
          return
        end

        if col.null?(r)
          json.field(name) { json.null }
          return
        end

        case col
        when Columnar::BooleanArray then json.field(name, col.raw_value(r))
        when Columnar::Int8Array    then json.field(name, col.raw_value(r))
        when Columnar::Int16Array   then json.field(name, col.raw_value(r))
        when Columnar::Int32Array
          if data_type.kind.date32?
            json.field(name, format_date32(col.raw_value(r)))
          else
            json.field(name, col.raw_value(r))
          end
        when Columnar::Int64Array
          if data_type.kind.timestamp?
            json.field(name, format_timestamp(col.raw_value(r), data_type.time_unit))
          elsif data_type.kind.duration?
            json.field(name, format_duration(col.raw_value(r), data_type.time_unit))
          else
            json.field(name, col.raw_value(r))
          end
        when Columnar::UInt8Array  then json.field(name, col.raw_value(r))
        when Columnar::UInt16Array then json.field(name, col.raw_value(r))
        when Columnar::UInt32Array then json.field(name, col.raw_value(r))
        when Columnar::UInt64Array then json.field(name, col.raw_value(r))
        when Columnar::Float32Array
          v = col.raw_value(r)
          if v.nan? || v.infinite?
            json.field(name) { json.null }
          else
            json.field(name, v)
          end
        when Columnar::Float64Array
          v = col.raw_value(r)
          if v.nan? || v.infinite?
            json.field(name) { json.null }
          else
            json.field(name, v)
          end
        when Columnar::Utf8ViewArray
          json.field(name, String.new(col.raw_bytes(r)))
        else
          json.field(name, format_cell(col, r, data_type))
        end
      end

      private def write_json_scalar(
        json : JSON::Builder,
        name : String,
        val : ScalarValue::RawValue,
        data_type : Columnar::DataType,
      ) : Nil
        case val
        when Nil   then json.field(name) { json.null }
        when Bool  then json.field(name, val)
        when Int8  then json.field(name, val)
        when Int16 then json.field(name, val)
        when Int32
          if data_type.kind.date32?
            json.field(name, format_date32(val))
          else
            json.field(name, val)
          end
        when Int64
          if data_type.kind.timestamp?
            json.field(name, format_timestamp(val, data_type.time_unit))
          elsif data_type.kind.duration?
            json.field(name, format_duration(val, data_type.time_unit))
          else
            json.field(name, val)
          end
        when UInt8  then json.field(name, val)
        when UInt16 then json.field(name, val)
        when UInt32 then json.field(name, val)
        when UInt64 then json.field(name, val)
        when Float32
          (val.nan? || val.infinite?) ? json.field(name) { json.null } : json.field(name, val)
        when Float64
          (val.nan? || val.infinite?) ? json.field(name) { json.null } : json.field(name, val)
        when String then json.field(name, val)
        end
      end

      # ------------------------------------------------------------------
      # Cell Extraction & Formatting Helpers
      # ------------------------------------------------------------------

      private def extract_display_rows(
        schema : Columnar::Schema,
        batches : Array(Columnar::RecordBatch),
      ) : Array(Array(String))
        rows = [] of Array(String)
        each_batch_row(batches) do |batch, r|
          row = Array(String).new(schema.size) do |c|
            col = batch[c]
            col.null?(r) ? NULL_DISPLAY : format_cell(col, r, schema.fields[c].data_type)
          end
          rows << row
        end
        rows
      end

      private def each_batch_row(batches : Array(Columnar::RecordBatch), &) : Nil
        batches.each do |batch|
          next if batch.empty?
          if sel = batch.selection
            sel_ptr = sel.indices_ptr
            sel.length.times do |k|
              yield batch, sel_ptr[k].to_i32
            end
          else
            batch.physical_row_count.times do |r|
              yield batch, r
            end
          end
        end
      end

      private def compute_widths(headers : Array(String), rows : Array(Array(String))) : Array(Int32)
        widths = headers.map(&.size)
        rows.each do |row|
          row.each_with_index do |cell, idx|
            if idx < widths.size && cell.size > widths[idx]
              widths[idx] = cell.size
            end
          end
        end
        widths
      end

      private def format_cell(
        col : Columnar::ColumnArray,
        r : Int32,
        data_type : Columnar::DataType,
      ) : String
        if col.is_a?(Columnar::ConstantArray)
          return col.value.null?(0) ? NULL_DISPLAY : format_cell(col.value, 0, data_type)
        end

        case col
        when Columnar::BooleanArray then col.raw_value(r) ? "true" : "false"
        when Columnar::Int8Array    then col.raw_value(r).to_s
        when Columnar::Int16Array   then col.raw_value(r).to_s
        when Columnar::Int32Array
          v = col.raw_value(r)
          data_type.kind.date32? ? format_date32(v) : v.to_s
        when Columnar::Int64Array
          v = col.raw_value(r)
          if data_type.kind.timestamp?
            format_timestamp(v, data_type.time_unit)
          elsif data_type.kind.duration?
            format_duration(v, data_type.time_unit)
          else
            v.to_s
          end
        when Columnar::UInt8Array   then col.raw_value(r).to_s
        when Columnar::UInt16Array  then col.raw_value(r).to_s
        when Columnar::UInt32Array  then col.raw_value(r).to_s
        when Columnar::UInt64Array  then col.raw_value(r).to_s
        when Columnar::Float32Array then col.raw_value(r).to_s
        when Columnar::Float64Array then col.raw_value(r).to_s
        when Columnar::Utf8ViewArray
          String.new(col.raw_bytes(r))
        else
          "<#{col.data_type}>"
        end
      end

      private def format_scalar_value(val : ScalarValue::RawValue, data_type : Columnar::DataType) : String
        case val
        when Nil   then NULL_DISPLAY
        when Bool  then val ? "true" : "false"
        when Int32 then data_type.kind.date32? ? format_date32(val) : val.to_s
        when Int64
          if data_type.kind.timestamp?
            format_timestamp(val, data_type.time_unit)
          elsif data_type.kind.duration?
            format_duration(val, data_type.time_unit)
          else
            val.to_s
          end
        else
          val.to_s
        end
      end

      private def format_date32(days : Int32) : String
        Time.unix(days.to_i64 * 86_400_i64).to_s("%Y-%m-%d")
      rescue
        days.to_s
      end

      private def format_timestamp(value : Int64, unit : Columnar::TimeUnit?) : String
        u = unit || Columnar::TimeUnit::Nanosecond
        t = case u
            when .second?      then Time.unix(value)
            when .millisecond? then Time.unix_ms(value)
            when .microsecond? then Time.unix_ns(value * 1_000_i64)
            else                    Time.unix_ns(value)
            end
        t.to_rfc3339
      rescue
        value.to_s
      end

      private def format_duration(value : Int64, unit : Columnar::TimeUnit?) : String
        u = unit || Columnar::TimeUnit::Nanosecond
        suffix = case u
                 when .second?      then "s"
                 when .millisecond? then "ms"
                 when .microsecond? then "us"
                 else                    "ns"
                 end
        "#{value}#{suffix}"
      end
    end
  end
end
