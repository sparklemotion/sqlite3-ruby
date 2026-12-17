require "helper"
require "tempfile"
require "pathname"

module SQLite3
  class FakeExtensionSpecifier
    def self.to_path
      "/path/to/extension"
    end
  end

  class TestDatabase < SQLite3::TestCase
    attr_reader :db

    def setup
      @db = SQLite3::Database.new(":memory:")
      super
    end

    def teardown
      @db.close unless @db.closed?
    end

    def native_utf16_encoding
      ([1].pack("I") == [1].pack("N")) ? Encoding::UTF_16BE : Encoding::UTF_16LE
    end

    def mock_database_load_extension_internal(db)
      class << db
        attr_reader :load_extension_internal_path

        def load_extension_internal(path)
          @load_extension_internal_path ||= []
          @load_extension_internal_path << path
        end
      end
    end

    def test_typed_data_struct_name
      skip("ObjectSpace.dump is CRuby-specific") unless RUBY_ENGINE == "ruby"
      require "objspace"
      require "json"

      assert_equal "SQLite3::Database", JSON.parse(ObjectSpace.dump(@db))["struct"]
    end

    def test_custom_function_encoding
      @db.execute("CREATE TABLE
                       sourceTable(
                         sourceData TEXT);")
      @db.execute("INSERT INTO sourceTable
                     VALUES ('abcde');")

      @db.create_function("GetCopy", 1) { |func, value|
        func.result = value
      }

      @db.transaction { |t|
        t.execute("CREATE TABLE
                         afterTable(
                           beforeData TEXT,
                           afterData TEXT);".squeeze(" "))

        t.execute("INSERT INTO afterTable
                       SELECT
                         sourceData,
                         GetCopy(sourceData)
                       FROM sourceTable;")
      }

      assert_equal(1, @db.get_first_value("SELECT 1
                                        FROM afterTable
                                        WHERE beforeData = afterData
                                        LIMIT 1;"))
    end

    def test_segv
      assert_raises { SQLite3::Database.new 1 } # rubocop:disable Minitest/UnspecifiedException
    end

    def test_open_v2_raises_when_database_is_already_open
      assert_raise(SQLite3::Exception) do
        db.send(:open_v2, ":memory:", Constants::Open::READWRITE | Constants::Open::CREATE, nil)
      end
    end

    def test_open16_raises_when_database_is_already_open
      assert_raise(SQLite3::Exception) do
        db.send(:open16, ":memory:".encode(Encoding::UTF_16LE))
      end
    end

    def test_db_filename
      tf = nil
      assert_equal "", @db.filename("main")
      tf = Tempfile.new "thing"
      @db = SQLite3::Database.new tf.path
      assert_equal File.realdirpath(tf.path), File.realdirpath(@db.filename("main"))
    ensure
      tf&.unlink
    end

    def test_filename
      tf = nil
      assert_equal "", @db.filename
      tf = Tempfile.new "thing"
      @db = SQLite3::Database.new tf.path
      assert_equal File.realdirpath(tf.path), File.realdirpath(@db.filename)
    ensure
      tf&.unlink
    end

    def test_filename_with_attachment
      tf = nil
      assert_equal "", @db.filename
      tf = Tempfile.new "thing"
      @db.execute "ATTACH DATABASE '#{tf.path}' AS 'testing'"

      assert_equal File.realdirpath(tf.path), File.realdirpath(@db.filename("testing"))
    ensure
      tf&.unlink
    end

    def test_filename_to_path
      tf = Tempfile.new "thing"
      pn = Pathname tf.path
      db = SQLite3::Database.new pn
      assert_equal pn.realdirpath.to_s, File.realdirpath(db.filename)
    ensure
      tf&.close!
      db&.close
    end

    def test_error_code
      begin
        db.execute "SELECT"
      rescue SQLite3::SQLException => e
      end
      assert_equal 1, e.code
    end

    def test_extended_error_code
      db.extended_result_codes = true
      db.execute 'CREATE TABLE "employees" ("token" integer NOT NULL)'
      begin
        db.execute "INSERT INTO employees (token) VALUES (NULL)"
      rescue SQLite3::ConstraintException => e
      end
      assert_equal 1299, e.code
    end

    def test_bignum
      num = 4907021672125087844
      db.execute 'CREATE TABLE "employees" ("token" integer(8), "name" varchar(20) NOT NULL)'
      db.execute "INSERT INTO employees(name, token) VALUES('employee-1', ?)", [num]
      rows = db.execute "select token from employees"
      assert_equal num, rows.first.first
    end

    def test_blob
      @db.execute("CREATE TABLE blobs ( id INTEGER, hash BLOB(10) )")
      blob = Blob.new("foo\0bar")
      @db.execute("INSERT INTO blobs VALUES (0, ?)", [blob])
      assert_equal [[0, blob, blob.length, blob.length * 2]], @db.execute("SELECT id, hash, length(hash), length(hex(hash)) FROM blobs")
    end

    def test_get_first_row
      assert_equal [1], @db.get_first_row("SELECT 1")
    end

    def test_encoding
      assert @db.encoding, "database has encoding"
    end

    def test_changes
      @db.execute("CREATE TABLE items (id integer PRIMARY KEY AUTOINCREMENT, number integer)")
      assert_equal 0, @db.changes
      @db.execute("INSERT INTO items (number) VALUES (10)")
      assert_equal 1, @db.changes
      @db.execute_batch(
        "UPDATE items SET number = (number + :nn) WHERE (number = :n)",
        {"nn" => 20, "n" => 10}
      )
      assert_equal 1, @db.changes
      assert_equal [[30]], @db.execute("select number from items")
    end

    def test_batch_last_comment_is_processed
      assert_nil @db.execute_batch <<-EOSQL
        CREATE TABLE items (id integer PRIMARY KEY AUTOINCREMENT);
        -- omg
      EOSQL
    end

    def test_batch_last_expression_value_is_returned
      batch = <<-EOSQL
        CREATE TABLE items (id integer PRIMARY KEY AUTOINCREMENT);
        SELECT COUNT(*) FROM items;
      EOSQL

      assert_equal [0], @db.execute_batch(batch)
    end

    def test_execute_batch2
      @db.results_as_hash = true
      return_value = @db.execute_batch2 <<-EOSQL
        CREATE TABLE items (id integer PRIMARY KEY AUTOINCREMENT, name string);
        INSERT INTO items (name) VALUES ("foo");
        INSERT INTO items (name) VALUES ("bar");
        SELECT * FROM items;
      EOSQL
      assert_equal [{"id" => "1", "name" => "foo"}, {"id" => "2", "name" => "bar"}], return_value

      return_value = @db.execute_batch2("SELECT * FROM items;") do |result|
        result["id"] = result["id"].to_i
        result
      end
      assert_equal [{"id" => 1, "name" => "foo"}, {"id" => 2, "name" => "bar"}], return_value

      return_value = @db.execute_batch2('INSERT INTO items (name) VALUES ("oof")')
      assert_empty return_value

      return_value = @db.execute_batch2(
        'CREATE TABLE employees (id integer PRIMARY KEY AUTOINCREMENT, name string, age integer(3));
        INSERT INTO employees (age) VALUES (30);
        INSERT INTO employees (age) VALUES (40);
        INSERT INTO employees (age) VALUES (20);
        SELECT age FROM employees;'
      ) do |result|
        result["age"] = result["age"].to_i
        result
      end
      assert_equal [{"age" => 30}, {"age" => 40}, {"age" => 20}], return_value

      return_value = @db.execute_batch2("SELECT name FROM employees")
      assert_equal [{"name" => nil}, {"name" => nil}, {"name" => nil}], return_value

      @db.results_as_hash = false
      return_value = @db.execute_batch2(
        'CREATE TABLE managers (id integer PRIMARY KEY AUTOINCREMENT, age integer(3));
        INSERT INTO managers (age) VALUES (50);
        INSERT INTO managers (age) VALUES (60);
        SELECT id, age from managers;'
      ) do |result|
        result = result.map do |res|
          res.to_i
        end
        result
      end
      assert_equal [[1, 50], [2, 60]], return_value

      assert_raises(SQLite3::Exception) do
        # "names" is not a valid column
        @db.execute_batch2 'INSERT INTO items (names) VALUES ("bazz")'
      end
    end

    def test_new
      db = SQLite3::Database.new(":memory:")
      assert_instance_of(SQLite3::Database, db)
    ensure
      db&.close
    end

    def test_open
      db = SQLite3::Database.open(":memory:")
      assert_instance_of(SQLite3::Database, db)
    ensure
      db&.close
    end

    def test_open_returns_block_result
      result = SQLite3::Database.open(":memory:") do |db|
        :foo
      end
      assert_equal :foo, result
    end

    def test_new_yields_self
      thing = nil
      SQLite3::Database.new(":memory:") do |db|
        thing = db
      end
      assert_instance_of(SQLite3::Database, thing)
    end

    def test_open_yields_self
      thing = nil
      SQLite3::Database.open(":memory:") do |db|
        thing = db
      end
      assert_instance_of(SQLite3::Database, thing)
    end

    def test_new_with_options
      db = SQLite3::Database.new(":memory:".encode(native_utf16_encoding), utf16: true)
      assert_instance_of(SQLite3::Database, db)
    ensure
      db&.close
    end

    def test_new_with_filename_containing_null_byte_raises_and_creates_no_file
      Dir.mktmpdir do |dir|
        assert_raises(ArgumentError) { SQLite3::Database.new("#{dir}/prefix\0suffix.db") }
        assert_empty Dir.children(dir)
      end
    end

    def test_new_with_utf16_filename_containing_null_char_raises_and_creates_no_file
      Dir.mktmpdir do |dir|
        assert_raises(ArgumentError) { SQLite3::Database.new("#{dir}/prefix\0suffix.db".encode(native_utf16_encoding)) }
        assert_empty Dir.children(dir)
      end
    end

    def test_new_with_untagged_utf16_filename_and_utf16_option
      Dir.mktmpdir do |dir|
        untagged = "#{dir}/test.db".encode(native_utf16_encoding).force_encoding(Encoding::BINARY)
        db = SQLite3::Database.new(untagged, utf16: true)
        assert_path_exists("#{dir}/test.db")
      ensure
        db&.close
      end
    end

    def test_new_with_untagged_utf16_filename_containing_null_char_raises_and_creates_no_file
      Dir.mktmpdir do |dir|
        untagged = "#{dir}/prefix\0suffix.db".encode(native_utf16_encoding).force_encoding(Encoding::BINARY)
        assert_raises(ArgumentError) { SQLite3::Database.new(untagged, utf16: true) }
        assert_empty Dir.children(dir)
      end
    end

    def test_new_with_vfs_name_containing_null_byte_raises
      Dir.mktmpdir do |dir|
        assert_raises(ArgumentError) { SQLite3::Database.new("#{dir}/test.db", {}, "prefix\0suffix") }
        assert_empty Dir.children(dir)
      end
    end

    def test_close
      db = SQLite3::Database.new(":memory:")
      db.close
      assert_predicate db, :closed?
    end

    def test_block_closes_self
      thing = nil
      SQLite3::Database.new(":memory:") do |db|
        thing = db
        refute_predicate thing, :closed?
      end
      assert_predicate thing, :closed?
    end

    def test_open_with_block_closes_self
      thing = nil
      SQLite3::Database.open(":memory:") do |db|
        thing = db
        refute_predicate thing, :closed?
      end
      assert_predicate thing, :closed?
    end

    def test_block_closes_self_even_raised
      thing = nil
      begin
        SQLite3::Database.new(":memory:") do |db|
          thing = db
          raise
        end
      rescue
      end
      assert_predicate thing, :closed?
    end

    def test_open_with_block_closes_self_even_raised
      thing = nil
      begin
        SQLite3::Database.open(":memory:") do |db|
          thing = db
          raise
        end
      rescue
      end
      assert_predicate thing, :closed?
    end

    def test_prepare
      db = SQLite3::Database.new(":memory:")
      stmt = db.prepare('select "hello world"')
      assert_instance_of(SQLite3::Statement, stmt)
    ensure
      stmt&.close
    end

    def test_block_prepare_does_not_double_close
      db = SQLite3::Database.new(":memory:")
      r = db.prepare('select "hello world"') do |stmt|
        stmt.close
        :foo
      end
      assert_equal :foo, r
    end

    def test_execute_batch2_when_a_callback_mutates_the_sql_string
      @db.execute("CREATE TABLE t(x)")
      sql = +(1..40).map { |i| "INSERT INTO t VALUES(f(#{i}));" }.join(" ")
      @db.define_function("f") do |x|
        overwrite_in_place(sql)
        x
      end

      @db.execute_batch2(sql)

      assert_equal 40, @db.get_first_value("SELECT count(*) FROM t")
    end

    def test_prepare_when_the_authorizer_mutates_the_sql_string
      sql = +"SELECT 1; SELECT 2;"
      @db.authorizer = proc do
        overwrite_in_place(sql)
        0
      end

      stmt = @db.prepare(sql)

      assert_equal "SELECT 1;", stmt.sql
      assert_equal " SELECT 2;", stmt.remainder
    ensure
      stmt&.close
    end

    def test_prepare_error_when_the_authorizer_mutates_the_sql_string
      @db.execute("CREATE TABLE t(x)")
      sql = +"INSERT INTO t VALUES(1, 2);"
      @db.authorizer = proc do
        overwrite_in_place(sql)
        0
      end

      error = assert_raise(SQLite3::SQLException) { @db.prepare(sql) }

      assert_equal "INSERT INTO t VALUES(1, 2);", error.sql
    end

    private def overwrite_in_place(string)
      string.bytesize.times { |i| string.setbyte(i, "-".ord) }
    end

    def test_prepare_batch_split
      db = SQLite3::Database.new(":memory:")
      s1 = db.prepare("select 'asdf'; select 'qwer'; select 'côté'")

      assert_equal " select 'qwer'; select 'côté'", s1.remainder
      assert_equal Encoding::UTF_8, s1.remainder.encoding

      s2 = db.prepare(s1.remainder)

      assert_equal " select 'côté'", s2.remainder
      assert_equal Encoding::UTF_8, s2.remainder.encoding

      s3 = db.prepare(s2.remainder)

      assert_equal "", s3.remainder
      assert_equal Encoding::UTF_8, s3.remainder.encoding
    end

    def test_total_changes
      db = SQLite3::Database.new(":memory:")
      db.execute("create table foo ( a integer primary key, b text )")
      db.execute("insert into foo (b) values ('hello')")
      assert_equal 1, db.total_changes
    end

    def test_execute_returns_list_of_hash
      db = SQLite3::Database.new(":memory:", results_as_hash: true)
      db.execute("create table foo ( a integer primary key, b text )")
      db.execute("insert into foo (b) values ('hello')")
      rows = db.execute("select * from foo")
      assert_equal [{"a" => 1, "b" => "hello"}], rows
    end

    def test_execute_yields_hash
      db = SQLite3::Database.new(":memory:", results_as_hash: true)
      db.execute("create table foo ( a integer primary key, b text )")
      db.execute("insert into foo (b) values ('hello')")
      db.execute("select * from foo") do |row|
        assert_equal({"a" => 1, "b" => "hello"}, row)
      end
    end

    def test_table_info
      db = SQLite3::Database.new(":memory:", results_as_hash: true)
      db.execute("create table foo ( a integer primary key, b text )")
      info = [{
        "name" => "a",
        "pk" => 1,
        "notnull" => 0,
        "type" => "integer",
        "dflt_value" => nil,
        "cid" => 0
      },
        {
          "name" => "b",
          "pk" => 0,
          "notnull" => 0,
          "type" => "text",
          "dflt_value" => nil,
          "cid" => 1
        }]
      assert_equal info, db.table_info("foo")
    end

    def test_total_changes_closed
      db = SQLite3::Database.new(":memory:")
      db.close
      assert_raise(SQLite3::Exception) do
        db.total_changes
      end
    end

    def test_trace_requires_opendb
      @db.close
      assert_raise(SQLite3::Exception) do
        @db.trace { |x| }
      end
    end

    def test_trace_with_block
      result = nil
      @db.trace { |sql| result = sql }
      @db.execute "select 'foo'"
      assert_equal "select 'foo'", result
    end

    def test_trace_with_object
      obj = Class.new {
        attr_accessor :result
        def call sql
          @result = sql
        end
      }.new

      @db.trace(obj)
      @db.execute "select 'foo'"
      assert_equal "select 'foo'", obj.result
    end

    def test_trace_takes_nil
      @db.trace(nil)
      @db.execute "select 'foo'"
    end

    def test_last_insert_row_id_closed
      @db.close
      assert_raise(SQLite3::Exception) do
        @db.last_insert_row_id
      end
    end

    def test_define_function
      called_with = nil
      @db.define_function("hello") do |value|
        called_with = value
      end
      @db.execute("select hello(10)")
      assert_equal 10, called_with
    end

    def test_redefine_function_with_different_arity_does_not_use_freed_block
      @db.define_function("f") { |a| "orig" }
      @db.define_function("f") { |a, b| "new" }
      GC.start(full_mark: true, immediate_sweep: true)

      assert_equal ["orig"], @db.execute("select f(1)").first
    end

    def test_call_func_arg_type
      called_with = nil
      @db.define_function("hello") do |b, c, d|
        called_with = [b, c, d]
        nil
      end
      @db.execute("select hello(2.2, 'foo', NULL)")

      assert_in_delta(2.2, called_with[0], 0.0001)
      assert_equal("foo", called_with[1])
      assert_nil(called_with[2])
    end

    def test_define_varargs
      called_with = nil
      @db.define_function("hello") do |*args|
        called_with = args
        nil
      end
      @db.execute("select hello(2.2, 'foo', NULL)")

      assert_in_delta(2.2, called_with[0], 0.0001)
      assert_equal("foo", called_with[1])
      assert_nil(called_with[2])
    end

    def test_call_func_blob
      called_with = nil
      @db.define_function("hello") do |a, b|
        called_with = [a, b, a.length]
        nil
      end
      blob = Blob.new("a\0fine\0kettle\0of\0fish")
      @db.execute("select hello(?, length(?))", [blob, blob])
      assert_equal [blob, blob.length, 21], called_with
    end

    def test_call_func_text_with_embedded_nul
      called_with = nil
      @db.define_function("hello") do |a|
        called_with = a
        nil
      end
      @db.execute("create table texts ( text_value text )")
      @db.execute("insert into texts ( text_value ) values ( ? )", ["abc\0def"])
      @db.execute("select hello(text_value) from texts")
      assert_equal "abc\0def", called_with
      assert_equal 7, called_with.bytesize
    end

    def test_function_return
      @db.define_function("hello") { |a| 10 }
      assert_equal [10], @db.execute("select hello('world')").first
    end

    def test_function_return_types
      [10, 2.2, nil, "foo", Blob.new("foo\0bar")].each do |thing|
        @db.define_function("hello") { |a| thing }
        assert_equal [thing], @db.execute("select hello('world')").first
      end
    end

    def test_function_raises_on_returned_text_longer_than_int_max
      text = string_longer_than_int_max
      @db.define_function("huge") { |a| text }

      assert_raise(RangeError) { @db.execute("select huge(1)") }
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_function_raises_on_returned_blob_longer_than_int_max
      blob = string_longer_than_int_max(Encoding::BINARY)
      @db.define_function("huge") { |a| blob }

      assert_raise(RangeError) { @db.execute("select huge(1)") }
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_function_raise_propagates_and_connection_remains_usable
      @db.define_function("boom") { |a| raise "boom: #{a}" }

      error = assert_raise(RuntimeError) { @db.execute("select boom(1)") }
      assert_equal("boom: 1", error.message)

      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_function_raise_does_not_deadlock_other_threads_using_the_connection
      skip("interpreter doesn't support fork") unless Process.respond_to?(:fork)
      skip("valgrind doesn't handle forking") if i_am_running_in_valgrind

      @db.close
      read, write = IO.pipe
      old_stderr, $stderr = $stderr, StringIO.new
      pid = Process.fork do
        read.close
        db = SQLite3::Database.new(":memory:")
        db.define_function("boom") { |a| raise "boom" }
        begin
          db.execute("select boom(1)")
        rescue RuntimeError
        end
        Thread.new { db.execute("select 1") }.join
        write.write("ok")
        exit!
      end
      $stderr = old_stderr
      write.close

      result = IO.select([read], nil, nil, 10) && read.gets
      Process.kill(:KILL, pid) unless result
      Process.waitpid(pid)
      read.close

      assert_equal("ok", result, "second thread deadlocked on the connection after a function raised")
    end

    def test_function_raise_propagates_from_execute_batch2
      @db.define_function("boom") { |a| raise "boom: #{a}" }

      error = assert_raise(RuntimeError) { @db.execute_batch2("select boom(1)") }
      assert_equal("boom: 1", error.message)

      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_trace_raise_propagates_and_connection_remains_usable
      @db.trace { |sql| raise "trace: #{sql}" }

      error = assert_raise(RuntimeError) { @db.execute("select 1") }
      assert_equal("trace: select 1", error.message)

      @db.trace(nil)
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_trace_raise_propagates_from_execute_batch2
      @db.trace { |sql| raise "trace: #{sql}" }

      error = assert_raise(RuntimeError) { @db.execute_batch2("select 1") }
      assert_equal("trace: select 1", error.message)

      @db.trace(nil)
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_trace_throw_unwinds_to_its_catch
      @db.trace { |sql| throw :traced, sql }

      assert_equal("select 1", catch(:traced) { @db.execute("select 1") })

      @db.trace(nil)
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_function_throw_unwinds_to_its_catch
      @db.define_function("boom") { |a| throw :boom, a }

      assert_equal(1, catch(:boom) { @db.execute("select boom(1)") })

      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_trace_raise_is_not_taken_by_a_query_in_a_finalizer
      skip("GC.stress is too slow under valgrind") if i_am_running_in_valgrind
      skip("finalizers run on another thread on non-CRuby") unless RUBY_ENGINE == "ruby"

      probe = SQLite3::Database.new(":memory:").prepare("select 2")
      probe_results = []
      aggregator = Class.new do
        def step(*) = nil
        def finalize = 1
      end
      @db.define_aggregator("agg", aggregator.new)
      finalizer = proc { probe_results << probe.reset!.step }
      holder = Thread.new do
        Array.new(10) { Object.new.tap { |object| ObjectSpace.define_finalizer(object, finalizer) } }
      end.value
      @db.trace do
        finalized = holder.dup
        holder.clear
        raise "trace"
      ensure
        finalized.size
      end

      error = begin
        GC.stress = true
        assert_raise(RuntimeError) { @db.execute("select agg(1), agg(2)") }
      ensure
        GC.stress = false
      end

      assert_equal("trace", error.message)
      GC.start
      refute_empty(probe_results)
      assert_equal([[2]], probe_results.uniq)
    end

    def test_trace_that_deletes_fiber_locals_does_not_break_the_query
      @db.trace { Thread.current.keys.each { |key| Thread.current[key] = nil } }

      assert_equal([[1]], @db.execute("select 1"))
    end

    def test_trace_raise_does_not_deadlock_other_threads_using_the_connection
      assert_connection_usable_from_another_thread do
        db = SQLite3::Database.new(":memory:")
        db.trace { |sql| raise "trace" }
        assert_raise(RuntimeError) { db.execute("select 1") }
        db.trace(nil)
        db
      end
    end

    def test_authorizer_raise_propagates_and_connection_remains_usable
      @db.authorizer = proc { |*| raise "authorizer" }

      error = assert_raise(RuntimeError) { @db.execute("select 1") }
      assert_equal("authorizer", error.message)

      @db.authorizer = nil
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_authorizer_raise_propagates_from_execute_batch2
      @db.authorizer = proc { |*| raise "authorizer" }

      error = assert_raise(RuntimeError) { @db.execute_batch2("select 1") }
      assert_equal("authorizer", error.message)

      @db.authorizer = nil
      assert_equal([[2]], @db.execute("select 1 + 1"))
    end

    def test_authorizer_raise_does_not_deadlock_other_threads_using_the_connection
      assert_connection_usable_from_another_thread do
        db = SQLite3::Database.new(":memory:")
        db.authorizer = proc { |*| raise "authorizer" }
        assert_raise(RuntimeError) { db.execute("select 1") }
        db.authorizer = nil
        db
      end
    end

    def test_function_gc_segfault
      @db.create_function("bug", -1) { |func, *values| func.result = values.join }
      # With a lot of data and a lot of threads, try to induce a GC segfault.
      params = Array.new(127, "?" * 28000)
      proc = proc {
        db.execute("select bug(#{Array.new(params.length, "?").join(",")})", params)
      }
      m = Mutex.new
      30.times.map { Thread.new { m.synchronize { proc.call } } }.each(&:join)
    end

    def test_function_return_type_round_trip
      [10, 2.2, nil, "foo", Blob.new("foo\0bar")].each do |thing|
        @db.define_function("hello") { |a| a }
        assert_equal [thing], @db.execute("select hello(hello(?))", [thing]).first
      end
    end

    def test_define_function_closed
      @db.close
      assert_raise(SQLite3::Exception) do
        @db.define_function("foo") {}
      end
    end

    def test_interrupt_closed
      @db.close
      assert_raise(SQLite3::Exception) do
        @db.interrupt
      end
    end

    def test_statement_timeout_closed
      @db.close
      assert_raise(SQLite3::Exception) do
        @db.statement_timeout = 100
      end
    end

    def test_busy_timeout_when_conversion_closes_database
      timeout = converting_to(100, via: :to_int) { @db.close }
      assert_closed_error("database") { @db.busy_timeout = timeout }
    end

    def test_statement_timeout_when_conversion_closes_database
      timeout = converting_to(100, via: :to_int) { @db.close }
      assert_closed_error("database") { @db.statement_timeout = timeout }
    end

    def test_define_function_when_name_conversion_closes_database
      name = converting_to("foo", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.define_function(name) {} }
    end

    def test_define_function_with_flags_when_flags_conversion_closes_database
      flags = converting_to(SQLite3::Constants::TextRep::UTF8, via: :to_int) { @db.close }
      assert_closed_error("database") { @db.define_function_with_flags("foo", flags) {} }
    end

    def test_create_aggregate_when_arity_conversion_closes_database
      arity = converting_to(1, via: :to_int) { @db.close }
      assert_closed_error("database") do
        @db.create_aggregate("foo", arity) do
          step { |ctx, a| }
          finalize { |ctx| ctx.result = 1 }
        end
      end
    end

    def test_create_aggregate_when_name_conversion_closes_database
      name = converting_to("foo", via: :to_str) { @db.close }
      assert_closed_error("database") do
        @db.create_aggregate(name, 1) do
          step { |ctx, a| }
          finalize { |ctx| ctx.result = 1 }
        end
      end
    end

    def test_create_aggregate_handler_when_arity_closes_database
      db = @db
      handler = Class.new do
        define_singleton_method(:name) { "foo" }
        define_singleton_method(:arity) do
          db.close
          1
        end
      end
      assert_closed_error("database") { @db.create_aggregate_handler(handler) }
    end

    def test_collation_when_name_conversion_closes_database
      name = converting_to("foo", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.collation(name, Object.new) }
    end

    def test_filename_when_conversion_closes_database
      name = converting_to("main", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.filename(name) }
    end

    def test_execute_batch2_when_sql_conversion_closes_database
      sql = converting_to("select 1", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.execute_batch2(sql) }
    end

    def test_enable_load_extension_when_conversion_closes_database
      skip("extensions are not supported") unless @db.respond_to?(:enable_load_extension)

      onoff = converting_to(0, via: :to_int) { @db.close }
      assert_closed_error("database") { @db.enable_load_extension(onoff) }
    end

    def test_load_extension_when_path_conversion_closes_database
      skip("extensions are not supported") unless @db.respond_to?(:load_extension_internal, true)

      path = converting_to("/path/to/extension", via: :to_str) { @db.close }
      specifier = Struct.new(:to_path).new(path)
      assert_closed_error("database") { @db.load_extension(specifier) }
    end

    def test_define_aggregate
      @db.execute "create table foo ( a integer primary key, b text )"
      @db.execute "insert into foo ( b ) values ( 'foo' )"
      @db.execute "insert into foo ( b ) values ( 'bar' )"
      @db.execute "insert into foo ( b ) values ( 'baz' )"

      acc = Class.new {
        attr_reader :sum
        alias_method :finalize, :sum
        def initialize
          @sum = 0
        end

        def step a
          @sum += a
        end
      }.new

      @db.define_aggregator("accumulate", acc)
      value = @db.get_first_value("select accumulate(a) from foo")
      assert_equal 6, value
    end

    def test_authorizer_ok
      statements = []

      @db.authorizer = Class.new {
        def call action, a, b, c, d
          true
        end
      }.new
      statements << @db.prepare("select 'fooooo'")

      @db.authorizer = Class.new {
        def call action, a, b, c, d
          0
        end
      }.new
      statements << @db.prepare("select 'fooooo'")
    ensure
      statements.each(&:close)
    end

    def test_authorizer_ignore
      @db.authorizer = Class.new {
        def call action, a, b, c, d
          nil
        end
      }.new
      stmt = @db.prepare("select 'fooooo'")
      assert_nil stmt.step
    ensure
      stmt&.close
    end

    def test_authorizer_fail
      @db.authorizer = Class.new {
        def call action, a, b, c, d
          false
        end
      }.new
      assert_raises(SQLite3::AuthorizationException) do
        @db.prepare("select 'fooooo'")
      end
    end

    def test_remove_auth
      @db.authorizer = Class.new {
        def call action, a, b, c, d
          false
        end
      }.new
      assert_raises(SQLite3::AuthorizationException) do
        @db.prepare("select 'fooooo'")
      end

      @db.authorizer = nil
      s = @db.prepare("select 'fooooo'")
    ensure
      s&.close
    end

    def test_close_with_open_statements
      s = @db.prepare("select 'foo'")
      assert_nothing_raised do # formerly raised SQLite3::BusyException
        @db.close
      end
    ensure
      s&.close
    end

    def test_execute_with_empty_bind_params
      assert_equal [["foo"]], @db.execute("select 'foo'", [])
    end

    def test_query_with_named_bind_params
      resultset = @db.query("select :n", {"n" => "foo"})
      assert_equal [["foo"]], resultset.to_a
    ensure
      resultset&.close
    end

    def test_execute_with_named_bind_params
      assert_equal [["foo"]], @db.execute("select :n", {"n" => "foo"})
    end

    def test_strict_mode
      unless Gem::Requirement.new(">= 3.29.0").satisfied_by?(Gem::Version.new(SQLite3::SQLITE_VERSION))
        skip("strict mode feature not available in #{SQLite3::SQLITE_VERSION}")
      end

      db = SQLite3::Database.new(":memory:")
      db.execute("create table numbers (val int);")
      db.execute('create index index_numbers_nope ON numbers ("nope");') # nothing raised

      db = SQLite3::Database.new(":memory:", strict: true)
      db.execute("create table numbers (val int);")
      error = assert_raises SQLite3::SQLException do
        db.execute('create index index_numbers_nope ON numbers ("nope");')
      end
      assert_match(/no such column: "?nope"?/, error.message)
    end

    def test_load_extension_is_defined_on_expected_platforms
      if ::RUBY_PLATFORM =~ /mingw|mswin/ && SQLite3::SQLITE_PACKAGED_LIBRARIES
        skip("as of sqlite 3.48.0, the autoconf amalgamation does not reliably find dlopen" \
             "on windows when building sqlite from source")
      end
      assert_respond_to(db, :load_extension)
      assert_respond_to(db, :enable_load_extension)
    end

    def test_load_extension_error_with_nonexistent_path
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)
      db.enable_load_extension(true)

      assert_raises(SQLite3::Exception) { db.load_extension("/nonexistent/path") }
      assert_raises(SQLite3::Exception) { db.load_extension(Pathname.new("nonexistent")) }
    end

    def test_load_extension_error_with_invalid_argument
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)
      db.enable_load_extension(true)

      assert_raises(TypeError) { db.load_extension(1) }
      assert_raises(TypeError) { db.load_extension({a: 1}) }
      assert_raises(TypeError) { db.load_extension([]) }
      assert_raises(TypeError) { db.load_extension(Object.new) }
    end

    def test_load_extension_with_an_extension_descriptor
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)

      mock_database_load_extension_internal(db)

      db.load_extension(Pathname.new("/path/to/ext2"))
      assert_equal(["/path/to/ext2"], db.load_extension_internal_path)

      db.load_extension_internal_path.clear # reset

      db.load_extension(FakeExtensionSpecifier)
      assert_equal(["/path/to/extension"], db.load_extension_internal_path)
    end

    def test_initialize_extensions_with_extensions_calls_enable_load_extension
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)

      mock_database_load_extension_internal(db)

      class << db
        attr_accessor :enable_load_extension_called
        attr_reader :enable_load_extension_arg

        def reset_test
          @enable_load_extension_called = 0
          @enable_load_extension_arg = []
        end

        def enable_load_extension(val)
          @enable_load_extension_called += 1
          @enable_load_extension_arg << val
        end
      end

      db.reset_test
      db.initialize_extensions(nil)
      assert_equal(0, db.enable_load_extension_called)

      db.reset_test
      db.initialize_extensions([])
      assert_equal(0, db.enable_load_extension_called)

      db.reset_test
      db.initialize_extensions(["/path/to/extension"])
      assert_equal(2, db.enable_load_extension_called)
      assert_equal([true, false], db.enable_load_extension_arg)

      db.reset_test
      db.initialize_extensions([FakeExtensionSpecifier])
      assert_equal(2, db.enable_load_extension_called)
      assert_equal([true, false], db.enable_load_extension_arg)
    end

    def test_initialize_extensions_object_is_an_extension_specifier
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)

      mock_database_load_extension_internal(db)

      db.initialize_extensions([Pathname.new("/path/to/extension")])
      assert_equal(["/path/to/extension"], db.load_extension_internal_path)

      db.load_extension_internal_path.clear # reset

      db.initialize_extensions([FakeExtensionSpecifier])
      assert_equal(["/path/to/extension"], db.load_extension_internal_path)
    end

    def test_initialize_extensions_object_not_an_extension_specifier
      skip("extensions are not enabled") unless db.respond_to?(:enable_load_extension)

      mock_database_load_extension_internal(db)

      db.initialize_extensions(["/path/to/extension"])
      assert_equal(["/path/to/extension"], db.load_extension_internal_path)

      assert_raises(TypeError) { db.initialize_extensions([Class.new]) }

      assert_raises(TypeError) { db.initialize_extensions(FakeExtensionSpecifier) }
    end

    def test_initialize_with_extensions_calls_initialize_extensions
      # ephemeral class to capture arguments passed to initialize_extensions
      klass = Class.new(SQLite3::Database) do
        attr :initialize_extensions_called, :initialize_extensions_arg

        def initialize_extensions(extensions)
          @initialize_extensions_called = true
          @initialize_extensions_arg = extensions
        end
      end

      db = klass.new(":memory:")
      assert(db.initialize_extensions_called)
      assert_nil(db.initialize_extensions_arg)

      db = klass.new(":memory:", extensions: [])
      assert(db.initialize_extensions_called)
      assert_empty(db.initialize_extensions_arg)

      db = klass.new(":memory:", extensions: ["path/to/ext1", "path/to/ext2", FakeExtensionSpecifier])
      assert(db.initialize_extensions_called)
      assert_equal(["path/to/ext1", "path/to/ext2", FakeExtensionSpecifier], db.initialize_extensions_arg)
    end

    def test_raw_float_infinity
      # https://github.com/sparklemotion/sqlite3-ruby/issues/396
      skip if SQLite3::SQLITE_LOADED_VERSION == "3.43.0"

      db = SQLite3::Database.new ":memory:"
      db.execute("create table foo (temperature float)")
      db.execute("insert into foo values (?)", 37.5)
      db.execute("insert into foo values (?)", Float::INFINITY)
      assert_equal Float::INFINITY, db.execute("select avg(temperature) from foo").first.first
    end

    def test_default_transaction_mode
      tf = Tempfile.new "database_default_transaction_mode"
      SQLite3::Database.new(tf.path) do |db|
        db.execute("create table foo (score int)")
        db.execute("insert into foo values (?)", 1)
      end

      test_cases = [
        {mode: nil, read: true, write: true},
        {mode: :deferred, read: true, write: true},
        {mode: :immediate, read: true, write: false},
        {mode: :exclusive, read: false, write: false}
      ]

      test_cases.each do |item|
        db = SQLite3::Database.new tf.path, default_transaction_mode: item[:mode]
        db2 = SQLite3::Database.new tf.path
        db.transaction do
          sql_for_read_test = "select * from foo"
          if item[:read]
            assert_nothing_raised { db2.execute(sql_for_read_test) }
          else
            assert_raises(SQLite3::BusyException) { db2.execute(sql_for_read_test) }
          end

          sql_for_write_test = "insert into foo values (2)"
          if item[:write]
            assert_nothing_raised { db2.execute(sql_for_write_test) }
          else
            assert_raises(SQLite3::BusyException) { db2.execute(sql_for_write_test) }
          end
        end
      ensure
        db.close if db && !db.closed?
        db2.close if db2 && !db2.closed?
      end
    ensure
      tf&.unlink
    end

    def test_transaction_returns_true_without_block
      assert @db.transaction
    end

    def test_transaction_returns_block_result
      result = @db.transaction { :foo }
      assert_equal :foo, result
    end

    def test_sqlite_dbpage_vtab
      skip("sqlite_dbpage not supported") unless SQLite3::SQLITE_PACKAGED_LIBRARIES

      assert_nothing_raised { @db.execute("select count(*) from sqlite_dbpage") }
    end

    def test_dbstat_table_exists
      skip("dbstat not supported") unless SQLite3::SQLITE_PACKAGED_LIBRARIES

      assert_nothing_raised { @db.execute("select * from dbstat") }
    end

    def test_serialize
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      @db.execute("create table foo (a integer, b text)")
      @db.execute("insert into foo (a, b) values (1, 'hello')")
      @db.execute("insert into foo (a, b) values (2, 'world')")

      data = @db.serialize
      assert_instance_of(String, data)
      assert_equal(Encoding::ASCII_8BIT, data.encoding)
      refute_empty(data)
      assert_equal("SQLite format 3\0", data[0, 16])
    end

    def test_serialize_with_database_name
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      @db.execute("create table foo (a integer)")
      @db.execute("insert into foo values (42)")

      data = @db.serialize("main")
      assert_instance_of(String, data)
      assert_equal("SQLite format 3\0", data[0, 16])
    end

    def test_serialize_closed_database
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      @db.close
      assert_raise(SQLite3::Exception) { @db.serialize }
    end

    def test_serialize_when_name_conversion_closes_database
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      name = converting_to("main", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.serialize(name) }
    end

    def test_deserialize
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      # Create a source database with data
      source = SQLite3::Database.new(":memory:")
      source.execute("create table foo (a integer, b text)")
      source.execute("insert into foo values (1, 'hello')")
      source.execute("insert into foo values (2, 'world')")

      # Serialize and deserialize into target
      data = source.serialize
      @db.deserialize(data)

      # Verify the data was transferred
      rows = @db.execute("select * from foo order by a")
      assert_equal [[1, "hello"], [2, "world"]], rows
    ensure # rubocop:disable Minitest/SkipEnsure
      source&.close
    end

    def test_deserialize_round_trip
      skip("serialize/deserialize not supported") unless @db.respond_to?(:serialize) && @db.respond_to?(:deserialize)

      # Create and populate a database
      @db.execute("create table users (id integer primary key, name text, score real)")
      @db.execute("insert into users values (1, 'Alice', 95.5)")
      @db.execute("insert into users values (2, 'Bob', 87.3)")
      @db.execute("insert into users values (3, 'Charlie', 92.1)")

      # Serialize
      data = @db.serialize

      # Create a new database and deserialize into it
      db2 = SQLite3::Database.new(":memory:")
      db2.deserialize(data)

      # Verify the data matches
      original_rows = @db.execute("select * from users order by id")
      restored_rows = db2.execute("select * from users order by id")
      assert_equal original_rows, restored_rows

      # Verify we can still modify the restored database
      db2.execute("insert into users values (4, 'Diana', 88.8)")
      assert_equal 4, db2.execute("select count(*) from users").first.first
    ensure # rubocop:disable Minitest/SkipEnsure
      db2&.close
    end

    def test_deserialize_with_database_name
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      # Create a source database
      source = SQLite3::Database.new(":memory:")
      source.execute("create table items (x integer)")
      source.execute("insert into items values (42)")
      data = source.serialize

      # Deserialize into main
      @db.deserialize(data, "main")
      assert_equal [[42]], @db.execute("select x from items")
    ensure # rubocop:disable Minitest/SkipEnsure
      source&.close
    end

    def test_deserialize_is_defined_only_for_sqlite_3_54_0_or_later
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      assert_equal(SQLite3.libversion >= 3_054_000, @db.respond_to?(:deserialize))
    end

    def test_deserialize_closed_database
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      data = "SQLite format 3\0" + ("\0" * 84) # minimal header
      @db.close
      assert_raise(SQLite3::Exception) { @db.deserialize(data) }
    end

    def test_deserialize_when_data_conversion_closes_database
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      data = converting_to(SQLite3::Database.new(":memory:").serialize, via: :to_str) { @db.close }
      assert_closed_error("database") { @db.deserialize(data) }
    end

    def test_deserialize_when_name_conversion_closes_database
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      name = converting_to("main", via: :to_str) { @db.close }
      assert_closed_error("database") { @db.deserialize(SQLite3::Database.new(":memory:").serialize, name) }
    end

    def test_deserialize_invalid_data
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      # Deserializing invalid data should raise an error when accessed
      @db.deserialize("not a valid database")
      assert_raise(SQLite3::Exception) { @db.execute("select 1") }
    end

    def test_serialize_unknown_database_name
      skip("serialize not supported") unless @db.respond_to?(:serialize)

      e = assert_raise(SQLite3::Exception) { @db.serialize("nope") }
      assert_match(/nope/, e.message)
    end

    def test_deserialize_empty_string
      skip("deserialize not supported") unless @db.respond_to?(:deserialize)

      @db.execute("create table foo (a integer)")
      @db.deserialize("")

      assert_empty(@db.execute("select * from sqlite_master"))
    end
  end
end
