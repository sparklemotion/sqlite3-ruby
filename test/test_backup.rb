require "helper"

module SQLite3
  if defined?(SQLite3::Backup)
    class TestBackup < SQLite3::TestCase
      def setup
        @sdb = SQLite3::Database.new(":memory:")
        @ddb = SQLite3::Database.new(":memory:")
        @sdb.execute("CREATE TABLE foo (idx, val);")
        @data = ("A".."Z").map { |x| x * 40 }
        @data.each_with_index do |v, i|
          @sdb.execute("INSERT INTO foo (idx, val) VALUES (?, ?);", [i, v])
        end
      end

      def test_backup_step
        b = SQLite3::Backup.new(@ddb, "main", @sdb, "main")
        while b.step(1) == SQLite3::Constants::ErrorCode::OK
          assert_not_equal(0, b.remaining)
        end
        assert_equal(0, b.remaining)
        b.finish
        assert_equal(@data.length, @ddb.execute("SELECT * FROM foo;").length)
      end

      def test_backup_all
        b = SQLite3::Backup.new(@ddb, "main", @sdb, "main")
        assert_equal(SQLite3::Constants::ErrorCode::DONE, b.step(-1))
        assert_equal(0, b.remaining)
        b.finish
        assert_equal(@data.length, @ddb.execute("SELECT * FROM foo;").length)
      end

      def test_new_when_destination_name_conversion_closes_destination
        name = converting_to("main", via: :to_str) { @ddb.close }
        error = assert_raise(ArgumentError) { SQLite3::Backup.new(@ddb, name, @sdb, "main") }
        assert_equal("cannot backup to a closed database", error.message)
      end

      def test_new_when_source_name_conversion_closes_source
        name = converting_to("main", via: :to_str) { @sdb.close }
        error = assert_raise(ArgumentError) { SQLite3::Backup.new(@ddb, "main", @sdb, name) }
        assert_equal("cannot backup from a closed database", error.message)
      end

      def test_step_when_conversion_finishes_backup
        b = SQLite3::Backup.new(@ddb, "main", @sdb, "main")
        pages = converting_to(-1, via: :to_int) { b.finish }
        assert_closed_error("backup") { b.step(pages) }
      end

      def test_backup_step_raises_the_busy_handler_exception
        Dir.mktmpdir do |dir|
          path = File.join(dir, "source.db")
          source = SQLite3::Database.new(path)
          source.execute("create table foo (a)")
          locker = SQLite3::Database.new(path)
          locker.execute("begin exclusive")
          source.busy_handler { |count| raise "busy" }
          backup = SQLite3::Backup.new(@ddb, "main", source, "main")

          error = assert_raise(RuntimeError) { backup.step(-1) }
          assert_equal("busy", error.message)

          backup.finish
          locker.execute("rollback")
          refute_predicate(locker, :transaction_active?)
        ensure
          locker&.close
          source&.close
        end
      end
    end
  end
end
