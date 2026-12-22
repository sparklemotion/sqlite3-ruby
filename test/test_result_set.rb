require "helper"
require "timeout"
require "tmpdir"

module SQLite3
  class TestResultSet < SQLite3::TestCase
    LONG_QUERY = <<~SQL
      with recursive c(x) as (select 1 union all select x + 1 from c where x < 3000000)
      select x from c
    SQL

    def setup
      @db = SQLite3::Database.new ":memory:"
      super
    end

    def teardown
      super
      @db.close
    end

    def test_each_hash
      @db.execute "create table foo ( a integer primary key, b text )"
      list = ("a".."z").to_a
      list.each do |t|
        @db.execute "insert into foo (b) values (\"#{t}\")"
      end

      rs = @db.prepare("select * from foo").execute
      rs.each_hash do |hash|
        assert_equal list[hash["a"] - 1], hash["b"]
      end
      rs.close
    end

    def test_next_hash
      @db.execute "create table foo ( a integer primary key, b text )"
      list = ("a".."z").to_a
      list.each do |t|
        @db.execute "insert into foo (b) values (\"#{t}\")"
      end

      rs = @db.prepare("select * from foo").execute
      rows = []
      while (row = rs.next_hash)
        rows << row
      end
      rows.each do |hash|
        assert_equal list[hash["a"] - 1], hash["b"]
      end
      rs.close
    end

    def test_to_a
      @db.execute "create table foo ( a integer primary key, b text )"
      @db.execute "insert into foo (b) values ('x'), ('y'), ('z')"

      rs = @db.prepare("select * from foo order by a").execute
      assert_equal [1, "x"], rs.next
      assert_equal [[2, "y"], [3, "z"]], rs.to_a
      assert_equal [], rs.to_a
      rs.close
    end

    def test_to_a_as_hash
      @db.results_as_hash = true
      @db.execute "create table foo ( a integer primary key, b text )"
      @db.execute "insert into foo (b) values ('x'), ('y'), ('z')"

      rs = @db.prepare("select * from foo order by a").execute
      assert_kind_of HashResultSet, rs
      assert_equal({"a" => 1, "b" => "x"}, rs.next)
      assert_equal [{"a" => 2, "b" => "y"}, {"a" => 3, "b" => "z"}], rs.to_a
      assert_equal [], rs.to_a
      rs.close
    end

    def test_to_a_as_hash_duplicate_column_names
      @db.results_as_hash = true
      assert_equal [{"a" => 2}], @db.execute("select 1 as a, 2 as a")
    end

    def test_to_a_can_be_interrupted
      assert_to_a_is_interrupted_before_the_last_row
    end

    def test_to_a_as_hash_can_be_interrupted
      @db.results_as_hash = true
      assert_to_a_is_interrupted_before_the_last_row
    end

    private def assert_to_a_is_interrupted_before_the_last_row
      stmt = @db.prepare(LONG_QUERY)
      rs = stmt.execute

      assert_raises(Timeout::Error) { Timeout.timeout(0.01) { rs.to_a } }
      refute_predicate stmt, :done?
    ensure
      stmt&.close
    end

    def test_to_a_as_hash_after_another_connection_changes_the_schema
      Dir.mktmpdir do |dir|
        path = File.join(dir, "test.db")
        db = SQLite3::Database.new(path, results_as_hash: true)
        other = SQLite3::Database.new(path)
        db.execute("create table foo (a, b)")
        db.execute("select * from foo")

        other.execute("drop table foo")
        other.execute("create table foo (b, a)")
        other.execute("insert into foo (a, b) values ('a-value', 'b-value')")

        assert_equal [{"a" => "a-value", "b" => "b-value"}], db.execute("select * from foo")
      ensure
        other&.close
        db&.close
      end
    end
  end
end
