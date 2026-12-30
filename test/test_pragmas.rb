require "helper"

module SQLite3
  class TestPragmas < SQLite3::TestCase
    BIGENDIAN = ([1].pack("I") == [1].pack("N"))

    class DatabaseTracker < SQLite3::Database
      attr_reader :test_statements

      def initialize(...)
        @test_statements = []
        super
      end

      def execute(sql, bind_vars = [], &block)
        @test_statements << sql
        super
      end
    end

    def setup
      super
      @db = DatabaseTracker.new(":memory:")
    end

    def teardown
      @db.close
    end

    def test_temp_store_mode
      @db.temp_store = "memory"
      assert_equal 2, @db.temp_store
      @db.temp_store = 1
      assert_equal 1, @db.temp_store
    end

    def test_encoding
      @db.encoding = "utf-16le"
      assert_equal Encoding.find("utf-16le"), @db.encoding
    end

    def test_pragma_errors
      assert_raises(SQLite3::Exception) do
        @db.set_enum_pragma("foo", "bar", [])
      end

      assert_raises(SQLite3::Exception) do
        @db.set_boolean_pragma("read_uncommitted", "foo")
      end

      assert_raises(SQLite3::Exception) do
        @db.set_boolean_pragma("read_uncommitted", 42)
      end
    end

    def test_invalid_pragma
      assert_raises(SQLite3::Exception) do
        @db.journal_mode = 0
      end
    end

    def test_set_enum_pragma_invalid_modes
      ["bogus", :bogus, 999, 1.0, nil, false, true].each do |mode|
        assert_raises(SQLite3::Exception) do
          @db.temp_store = mode
        end
      end
      assert_empty @db.test_statements
    end

    def test_set_enum_pragma_array_enums
      @db.set_enum_pragma("temp_store", "memory", [["memory", 2]])
      assert_equal ["PRAGMA temp_store='MEMORY'"], @db.test_statements
      assert_equal 2, @db.temp_store
    end

    def test_set_enum_pragma_symbol_and_zero
      @db.temp_store = :memory
      assert_equal 2, @db.temp_store
      @db.temp_store = 0
      assert_equal 0, @db.temp_store
    end

    def test_get_boolean_pragma
      refute(@db.get_boolean_pragma("read_uncommitted"))
    end

    def test_get_query_pragma_with_a_single_quote_in_the_parameter
      @db.execute(%(CREATE TABLE "it's" (name TEXT)))
      @db.execute(%(CREATE INDEX "it's_name" ON "it's" (name)))

      assert_equal(["it's_name"], @db.index_list("it's").map { |row| row[1] })
    end

    def test_get_query_pragma_parameter_cannot_end_the_string_literal
      @db.execute("CREATE TABLE users (name TEXT)")
      @db.execute("CREATE INDEX users_name ON users (name)")

      assert_empty(@db.index_list("users') --"))
    end

    def test_get_query_pragma_with_an_array_parameter
      @db.execute("CREATE TABLE users (name TEXT)")
      @db.execute("CREATE INDEX users_name ON users (name)")

      assert_equal(@db.index_list("users"), @db.index_list(["users"]))
      assert_empty(@db.index_list([]))
    end

    def test_integrity_check_and_quick_check_limit_the_number_of_errors
      @db.execute("CREATE TABLE users (age INTEGER CHECK (age > 0))")
      @db.ignore_check_constraints = true
      @db.execute("INSERT INTO users VALUES (-1), (-2), (-3)")
      @db.ignore_check_constraints = false

      assert_equal(3, @db.integrity_check.length)
      assert_equal(2, @db.integrity_check(2).length)
      assert_equal(2, @db.quick_check(2).length)
    end

    def test_set_boolean_pragma
      @db.set_boolean_pragma("read_uncommitted", 1)

      assert(@db.get_boolean_pragma("read_uncommitted"))
    ensure
      @db.set_boolean_pragma("read_uncommitted", 0)
    end

    def test_optimize_with_no_args
      @db.optimize

      assert_equal(["PRAGMA optimize"], @db.test_statements)
    end

    def test_optimize_with_args
      @db.optimize(Constants::Optimize::DEFAULT)
      @db.optimize(Constants::Optimize::ANALYZE_TABLES | Constants::Optimize::LIMIT_ANALYZE)
      @db.optimize(Constants::Optimize::ANALYZE_TABLES | Constants::Optimize::DEBUG)
      @db.optimize(Constants::Optimize::DEFAULT | Constants::Optimize::CHECK_ALL_TABLES)

      assert_equal(
        [
          "PRAGMA optimize=18",
          "PRAGMA optimize=18",
          "PRAGMA optimize=3",
          "PRAGMA optimize=65554"
        ],
        @db.test_statements
      )
    end

    def test_encoding_uppercase
      assert_equal(Encoding::UTF_8, @db.encoding)

      @db.encoding = "UTF-16"
      native = BIGENDIAN ? Encoding::UTF_16BE : Encoding::UTF_16LE
      assert_equal(native, @db.encoding)

      @db.encoding = "UTF-16LE"
      assert_equal(Encoding::UTF_16LE, @db.encoding)

      @db.encoding = "UTF-16BE"
      assert_equal(Encoding::UTF_16BE, @db.encoding)

      @db.encoding = "UTF-8"
      assert_equal(Encoding::UTF_8, @db.encoding)
    end

    def test_encoding_lowercase
      assert_equal(Encoding::UTF_8, @db.encoding)

      @db.encoding = "utf-16"
      native = BIGENDIAN ? Encoding::UTF_16BE : Encoding::UTF_16LE
      assert_equal(native, @db.encoding)

      @db.encoding = "utf-16le"
      assert_equal(Encoding::UTF_16LE, @db.encoding)

      @db.encoding = "utf-16be"
      assert_equal(Encoding::UTF_16BE, @db.encoding)

      @db.encoding = "utf-8"
      assert_equal(Encoding::UTF_8, @db.encoding)
    end

    def test_encoding_objects
      assert_equal(Encoding::UTF_8, @db.encoding)

      @db.encoding = Encoding::UTF_16
      native = BIGENDIAN ? Encoding::UTF_16BE : Encoding::UTF_16LE
      assert_equal(native, @db.encoding)

      @db.encoding = Encoding::UTF_16LE
      assert_equal(Encoding::UTF_16LE, @db.encoding)

      @db.encoding = Encoding::UTF_16BE
      assert_equal(Encoding::UTF_16BE, @db.encoding)

      @db.encoding = Encoding::UTF_8
      assert_equal(Encoding::UTF_8, @db.encoding)
    end
  end
end
