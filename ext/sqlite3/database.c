#include <sqlite3_ruby.h>
#include <aggregator.h>

#ifdef _MSC_VER
#pragma warning( push )
#pragma warning( disable : 4028 )
#endif

#define REQUIRE_OPEN_DB(_ctxt) \
  if(!_ctxt->db) \
    rb_raise(rb_path2class("SQLite3::Exception"), "cannot use a closed database");

#define REQUIRE_CLOSED_DB(_ctxt) \
  if(_ctxt->db) \
    rb_raise(rb_path2class("SQLite3::Exception"), "cannot open a database that is already open");

VALUE cSqlite3Database;

/* See adr/2024-09-fork-safety.md */
static void
discard_db(sqlite3RubyPtr ctx)
{
    sqlite3_file *sfile;
    int status;

#ifdef HAVE_SQLITE3_BACKUP_INIT
    rb_sqlite3_backup_finish_all(ctx, 1);
#endif

    // release as much heap memory as possible by deallocating non-essential memory
    // allocations held by the database library. Memory used to cache database pages to
    // improve performance is an example of non-essential memory.
    // on my development machine, this reduces the lost memory from 152k to 69k.
    sqlite3_db_release_memory(ctx->db);

    // release file descriptors
#ifdef HAVE_SQLITE3_DB_NAME
    const char *db_name;
    int j_db = 0;
    while ((db_name = sqlite3_db_name(ctx->db, j_db)) != NULL) {
        status = sqlite3_file_control(ctx->db, db_name, SQLITE_FCNTL_FILE_POINTER, &sfile);
        if (status == 0 && sfile->pMethods != NULL) {
            sfile->pMethods->xClose(sfile);
        }
        j_db++;
    }
#else
    status = sqlite3_file_control(ctx->db, NULL, SQLITE_FCNTL_FILE_POINTER, &sfile);
    if (status == 0 && sfile->pMethods != NULL) {
        sfile->pMethods->xClose(sfile);
    }
#endif

    status = sqlite3_file_control(ctx->db, NULL, SQLITE_FCNTL_JOURNAL_POINTER, &sfile);
    if (status == 0 && sfile->pMethods != NULL) {
        sfile->pMethods->xClose(sfile);
    }

    ctx->db = NULL;
    ctx->flags |= SQLITE3_RB_DATABASE_DISCARDED;
}

static void
close_or_discard_db(sqlite3RubyPtr ctx)
{
    if (ctx->db) {
        int is_readonly = (ctx->flags & SQLITE3_RB_DATABASE_READONLY);

        if (is_readonly || ctx->owner == getpid()) {
            // Ordinary close.
#ifdef HAVE_SQLITE3_BACKUP_INIT
            rb_sqlite3_backup_finish_all(ctx, 0);
#endif
            sqlite3_close_v2(ctx->db);
            ctx->db = NULL;
        } else {
            // This is an open connection carried across a fork(). "Discard" it.
            discard_db(ctx);
        }
    }
}


static void
database_mark(void *ctx)
{
    sqlite3RubyPtr c = (sqlite3RubyPtr)ctx;

    /* sqlite holds raw pointers to these, so they must not move. */
    rb_gc_mark(c->busy_handler);
    rb_gc_mark(c->trace_handler);
    rb_gc_mark(c->authorizer);

    rb_sqlite3_pin_array_and_contents(c->functions);
    rb_sqlite3_pin_array_and_contents(c->collations);
    rb_sqlite3_aggregator_pin(c->aggregators);
}

static void
deallocate(void *ctx)
{
    close_or_discard_db((sqlite3RubyPtr)ctx);
    xfree(ctx);
}

static size_t
database_memsize(const void *ctx)
{
    const sqlite3RubyPtr c = (const sqlite3RubyPtr)ctx;
    // NB: can't account for ctx->db because the type is incomplete.
    return sizeof(*c);
}

static const rb_data_type_t database_type = {
    .wrap_struct_name = "SQLite3::Database",
    .function = {
        .dmark = database_mark,
        .dfree = deallocate,
        .dsize = database_memsize,
    },
    .flags = RUBY_TYPED_WB_PROTECTED, // Not freed immediately because the dfree function do IOs.
};

static VALUE
allocate(VALUE klass)
{
    sqlite3RubyPtr ctx;
    VALUE object = TypedData_Make_Struct(klass, sqlite3Ruby, &database_type, ctx);
    ctx->owner = getpid();
    return object;
}

static char *
utf16_string_value_ptr(VALUE str)
{
    VALUE utf16str, codepoints;

    StringValue(str);

    utf16str = rb_str_dup(str);
    if (!UTF16_LE_P(utf16str) && !UTF16_BE_P(utf16str)) {
        /* an untagged string (the utf16 option) holds native-byte-order UTF-16 */
        const union { uint16_t u16; uint8_t u8[2]; } native = { 1 };
        rb_enc_associate_index(utf16str, rb_enc_find_index(native.u8[0] ? "UTF-16LE" : "UTF-16BE"));
    }
    codepoints = rb_funcall(utf16str, rb_intern("codepoints"), 0);
    if (RTEST(rb_funcall(codepoints, rb_intern("include?"), 1, INT2FIX(0)))) {
        rb_raise(rb_eArgError, "string contains null char");
    }

    rb_str_buf_cat(str, "\x00\x00", 2L);
    return RSTRING_PTR(str);
}

sqlite3RubyPtr
sqlite3_database_unwrap(VALUE database)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(database, sqlite3Ruby, &database_type, ctx);
    return ctx;
}

static VALUE
rb_sqlite3_open_v2(VALUE self, VALUE file, VALUE mode, VALUE zvfs)
{
    sqlite3RubyPtr ctx;
    int status;
    int flags;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_CLOSED_DB(ctx);

#if defined TAINTING_SUPPORT
#  if defined StringValueCStr
    StringValuePtr(file);
    rb_check_safe_obj(file);
#  else
    Check_SafeStr(file);
#  endif
#endif

    flags = NUM2INT(mode);
    status = sqlite3_open_v2(
                 StringValueCStr(file),
                 &ctx->db,
                 flags,
                 NIL_P(zvfs) ? NULL : StringValueCStr(zvfs)
             );

    if (status != SQLITE_OK) {
        char *msg = sqlite3_mprintf("%s", sqlite3_errmsg(ctx->db));
        sqlite3_close_v2(ctx->db);
        ctx->db = NULL;
        CHECK_MSG(ctx->db, status, msg);
    }

    if (flags & SQLITE_OPEN_READONLY) {
        ctx->flags |= SQLITE3_RB_DATABASE_READONLY;
    }

    return self;
}

static VALUE
rb_sqlite3_disable_quirk_mode(VALUE self)
{
#if defined SQLITE_DBCONFIG_DQS_DDL
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);

    if (!ctx->db) { return Qfalse; }

    sqlite3_db_config(ctx->db, SQLITE_DBCONFIG_DQS_DDL, 0, (void *)0);
    sqlite3_db_config(ctx->db, SQLITE_DBCONFIG_DQS_DML, 0, (void *)0);

    return Qtrue;
#else
    return Qfalse;
#endif
}

/*
 *  Close the database and release all associated resources.
 *
 *  ⚠ Writable connections that are carried across a <tt>fork()</tt> are not completely
 *  closed. {Sqlite does not support forking}[https://www.sqlite.org/howtocorrupt.html],
 *  and fully closing a writable connection that has been carried across a fork may corrupt the
 *  database. Since it is an incomplete close, not all memory resources are freed, but this is safer
 *  than risking data loss.
 *
 *  See rdoc-ref:adr/2024-09-fork-safety.md for more information on fork safety.
 */
static VALUE
sqlite3_rb_close(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);

#ifdef HAVE_SQLITE3_BACKUP_INIT
    rb_sqlite3_backup_require_idle(ctx);
#endif
    close_or_discard_db(ctx);

    return self;
}

/* private method, primarily for testing */
static VALUE
sqlite3_rb_discard(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);

    discard_db(ctx);

    return self;
}

/* call-seq: db.closed?
 *
 * Returns +true+ if this database instance has been closed (see #close).
 */
static VALUE
closed_p(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);

    if (!ctx->db) { return Qtrue; }

    return Qfalse;
}

/* call-seq: total_changes
 *
 * Returns the total number of changes made to this database instance
 * since it was opened.
 */
static VALUE
total_changes(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return INT2NUM(sqlite3_total_changes(ctx->db));
}

static VALUE
tracefunc_protected(VALUE args_value)
{
    VALUE *args = (VALUE *)args_value;
    return rb_funcall(args[0], rb_intern("call"), 1, rb_str_new2((const char *)args[1]));
}

static void
tracefunc(void *data, const char *sql)
{
    sqlite3RubyPtr ctx = (sqlite3RubyPtr)data;
    VALUE args[] = { ctx->trace_handler, (VALUE)sql };
    int failed;

    rb_sqlite3_protect_callback(tracefunc_protected, (VALUE)args, &failed);
}

/* call-seq:
 *    trace { |sql| ... }
 *    trace(Class.new { def call sql; end }.new)
 *
 * Installs (or removes) a block that will be invoked for every SQL
 * statement executed. The block receives one parameter: the SQL statement
 * executed. If the block is +nil+, any existing tracer will be uninstalled.
 */
static VALUE
trace(int argc, VALUE *argv, VALUE self)
{
    sqlite3RubyPtr ctx;
    VALUE block;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    rb_scan_args(argc, argv, "01", &block);

    if (NIL_P(block) && rb_block_given_p()) { block = rb_block_proc(); }

    RB_OBJ_WRITE(self, &ctx->trace_handler, block);

    sqlite3_trace(ctx->db, NIL_P(block) ? NULL : tracefunc, (void *)ctx);

    return self;
}

static VALUE
rb_sqlite3_busy_handler_protected(VALUE args_value)
{
    VALUE *args = (VALUE *)args_value;
    return rb_funcall(args[0], rb_intern("call"), 1, INT2NUM((int)args[1]));
}

static int
rb_sqlite3_busy_handler(void *context, int count)
{
    sqlite3RubyPtr ctx = (sqlite3RubyPtr)context;
    VALUE args[] = { ctx->busy_handler, (VALUE)count };
    VALUE result;
    int failed;

    result = rb_sqlite3_protect_callback(rb_sqlite3_busy_handler_protected, (VALUE)args, &failed);

    if (failed || Qfalse == result) { return 0; }

    return 1;
}

/* call-seq:
 *    busy_handler { |count| ... }
 *    busy_handler(Class.new { def call count; end }.new)
 *
 * Register a busy handler with this database instance. When a requested
 * resource is busy, this handler will be invoked. If the handler returns
 * +false+, the operation will be aborted; otherwise, the resource will
 * be requested again.
 *
 * The handler will be invoked with the name of the resource that was
 * busy, and the number of times it has been retried.
 *
 * See also the mutually exclusive #busy_timeout.
 */
static VALUE
busy_handler(int argc, VALUE *argv, VALUE self)
{
    sqlite3RubyPtr ctx;
    VALUE block;
    int status;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    rb_scan_args(argc, argv, "01", &block);

    if (NIL_P(block) && rb_block_given_p()) { block = rb_block_proc(); }
    RB_OBJ_WRITE(self, &ctx->busy_handler, block);

    status = sqlite3_busy_handler(
                 ctx->db,
                 NIL_P(block) ? NULL : rb_sqlite3_busy_handler,
                 (void *)ctx
             );

    CHECK(ctx->db, status);

    return self;
}

static int
rb_sqlite3_statement_timeout(void *context)
{
    sqlite3RubyPtr ctx = (sqlite3RubyPtr)context;
    struct timespec currentTime;
    clock_gettime(CLOCK_MONOTONIC, &currentTime);

    if (!timespecisset(&ctx->stmt_deadline)) {
        struct timespec timeout;
        timeout.tv_sec = ctx->stmt_timeout / 1000;
        timeout.tv_nsec = (ctx->stmt_timeout % 1000) * 1000000L;
        timespecadd(&currentTime, &timeout, &ctx->stmt_deadline);
    } else if (timespecafter(&currentTime, &ctx->stmt_deadline)) {
        return 1;
    }

    return 0;
}

/* call-seq: db.statement_timeout = ms
 *
 * Indicates that if a query lasts longer than the indicated number of
 * milliseconds, SQLite should interrupt that query and return an error.
 * By default, SQLite does not interrupt queries. To restore the default
 * behavior, send 0 as the +ms+ parameter.
 */
static VALUE
set_statement_timeout(VALUE self, VALUE milliseconds)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    ctx->stmt_timeout = NUM2INT(milliseconds);
    int n = NUM2INT(milliseconds) == 0 ? -1 : 1000;

    sqlite3_progress_handler(ctx->db, n, rb_sqlite3_statement_timeout, (void *)ctx);

    return self;
}

/* call-seq: last_insert_row_id
 *
 * Obtains the unique row ID of the last row to be inserted by this Database
 * instance.
 */
static VALUE
last_insert_row_id(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return LL2NUM(sqlite3_last_insert_rowid(ctx->db));
}

VALUE
sqlite3val2rb(sqlite3_value *val)
{
    VALUE rb_val;

    switch (sqlite3_value_type(val)) {
        case SQLITE_INTEGER:
            rb_val = LL2NUM(sqlite3_value_int64(val));
            break;
        case SQLITE_FLOAT:
            rb_val = rb_float_new(sqlite3_value_double(val));
            break;
        case SQLITE_TEXT: {
            const char *text = (const char *)sqlite3_value_text(val);
            int len = sqlite3_value_bytes(val);
            rb_val = rb_utf8_str_new(text, len);
            rb_obj_freeze(rb_val);
            break;
        }
        case SQLITE_BLOB: {
            int len = sqlite3_value_bytes(val);
            rb_val = rb_str_new((const char *)sqlite3_value_blob(val), len);
            rb_obj_freeze(rb_val);
            break;
        }
        case SQLITE_NULL:
            rb_val = Qnil;
            break;
        default:
            rb_raise(rb_eRuntimeError, "bad type");
    }

    return rb_val;
}

void
set_sqlite3_func_result(sqlite3_context *ctx, VALUE result)
{
    switch (TYPE(result)) {
        case T_NIL:
            sqlite3_result_null(ctx);
            break;
        case T_FIXNUM:
            sqlite3_result_int64(ctx, (sqlite3_int64)FIX2LONG(result));
            break;
        case T_BIGNUM: {
#if SIZEOF_LONG < 8
            sqlite3_int64 num64;

            if (bignum_to_int64(result, &num64)) {
                sqlite3_result_int64(ctx, num64);
                break;
            }
#endif
        }
        case T_FLOAT:
            sqlite3_result_double(ctx, NUM2DBL(result));
            break;
        case T_STRING:
            if (CLASS_OF(result) == cSqlite3Blob
                    || rb_enc_get_index(result) == rb_ascii8bit_encindex()
               ) {
                sqlite3_result_blob(
                    ctx,
                    (const void *)StringValuePtr(result),
                    RSTRING_LENINT(result),
                    SQLITE_TRANSIENT
                );
            } else {
                sqlite3_result_text(
                    ctx,
                    (const char *)StringValuePtr(result),
                    RSTRING_LENINT(result),
                    SQLITE_TRANSIENT
                );
            }
            break;
        default:
            rb_raise(rb_eRuntimeError, "can't return %s",
                     rb_class2name(CLASS_OF(result)));
    }
}

typedef struct {
    sqlite3_context *ctx;
    int argc;
    sqlite3_value **argv;
} rb_sqlite3_func_args_t;

static VALUE
rb_sqlite3_func_protected(VALUE func_args_value)
{
    rb_sqlite3_func_args_t *args = (rb_sqlite3_func_args_t *)func_args_value;
    VALUE callable = (VALUE)sqlite3_user_data(args->ctx);
    VALUE params = rb_ary_new2(args->argc);
    VALUE result;
    int i;

    for (i = 0; i < args->argc; i++) {
        VALUE param = sqlite3val2rb(args->argv[i]);
        rb_ary_push(params, param);
    }

    result = rb_apply(callable, rb_intern("call"), params);

    set_sqlite3_func_result(args->ctx, result);

    return Qnil;
}

static void
rb_sqlite3_func(sqlite3_context *ctx, int argc, sqlite3_value **argv)
{
    rb_sqlite3_func_args_t args = { .ctx = ctx, .argc = argc, .argv = argv };
    int failed;

    rb_sqlite3_protect_callback(rb_sqlite3_func_protected, (VALUE)&args, &failed);

    if (failed) {
        /* the user should never see this message, because Statement#step will
         * resume the Ruby exception instead */
        sqlite3_result_error(ctx, "Ruby Exception occurred", -1);
    }
}

#ifndef HAVE_RB_PROC_ARITY
int
rb_proc_arity(VALUE self)
{
    return (int)NUM2INT(rb_funcall(self, rb_intern("arity"), 0));
}
#endif

/* call-seq: define_function_with_flags(name, flags) { |args,...| }
 *
 * Define a function named +name+ with +args+ using TextRep bitflags +flags+.  The arity of the block
 * will be used as the arity for the function defined.
 */
static VALUE
define_function_with_flags(VALUE self, VALUE name, VALUE flags)
{
    sqlite3RubyPtr ctx;
    VALUE block, functions;
    int status;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    block = rb_block_proc();

    status = sqlite3_create_function(
                 ctx->db,
                 StringValuePtr(name),
                 rb_proc_arity(block),
                 NUM2INT(flags),
                 (void *)block,
                 rb_sqlite3_func,
                 NULL,
                 NULL
             );

    CHECK(ctx->db, status);

    functions = rb_iv_get(self, "@functions");
    rb_ary_push(functions, block);
    RB_OBJ_WRITE(self, &ctx->functions, functions);

    return self;
}

/* call-seq: define_function(name) { |args,...| }
 *
 * Define a function named +name+ with +args+.  The arity of the block
 * will be used as the arity for the function defined.
 */
static VALUE
define_function(VALUE self, VALUE name)
{
    return define_function_with_flags(self, name, INT2FIX(SQLITE_UTF8));
}

/* call-seq: interrupt
 *
 * Interrupts the currently executing operation, causing it to abort.
 */
static VALUE
interrupt(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    sqlite3_interrupt(ctx->db);

    return self;
}

/* call-seq: errmsg
 *
 * Return a string describing the last error to have occurred with this
 * database.
 */
static VALUE
errmsg(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return rb_str_new2(sqlite3_errmsg(ctx->db));
}

/* call-seq: errcode
 *
 * Return an integer representing the last error to have occurred with this
 * database.
 */
static VALUE
errcode_(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return INT2NUM(sqlite3_errcode(ctx->db));
}

/* call-seq: complete?(sql)
 *
 * Return +true+ if the string is a valid (ie, parsable) SQL statement, and
 * +false+ otherwise.
 */
static VALUE
complete_p(VALUE UNUSED(self), VALUE sql)
{
    if (sqlite3_complete(StringValuePtr(sql))) {
        return Qtrue;
    }

    return Qfalse;
}

/* call-seq: changes
 *
 * Returns the number of changes made to this database instance by the last
 * operation performed. Note that a "delete from table" without a where
 * clause will not affect this value.
 */
static VALUE
changes(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return INT2NUM(sqlite3_changes(ctx->db));
}

typedef struct {
    VALUE authorizer;
    int action;
    const char *a;
    const char *b;
    const char *c;
    const char *d;
} rb_sqlite3_auth_args_t;

static VALUE
rb_sqlite3_auth_protected(VALUE auth_args_value)
{
    rb_sqlite3_auth_args_t *args = (rb_sqlite3_auth_args_t *)auth_args_value;
    VALUE action = INT2NUM(args->action);
    VALUE a      = args->a ? rb_str_new2(args->a) : Qnil;
    VALUE b      = args->b ? rb_str_new2(args->b) : Qnil;
    VALUE c      = args->c ? rb_str_new2(args->c) : Qnil;
    VALUE d      = args->d ? rb_str_new2(args->d) : Qnil;
    VALUE result = rb_funcall(args->authorizer, rb_intern("call"), 5, action, a, b, c, d);

    if (T_FIXNUM == TYPE(result)) { return INT2FIX(NUM2INT(result)); }
    if (Qtrue == result) { return INT2FIX(SQLITE_OK); }
    if (Qfalse == result) { return INT2FIX(SQLITE_DENY); }

    return INT2FIX(SQLITE_IGNORE);
}

static int
rb_sqlite3_auth(
    void *ctx,
    int _action,
    const char *_a,
    const char *_b,
    const char *_c,
    const char *_d)
{
    sqlite3RubyPtr db_ctx = (sqlite3RubyPtr)ctx;
    rb_sqlite3_auth_args_t args = {
        .authorizer = db_ctx->authorizer, .action = _action, .a = _a, .b = _b, .c = _c, .d = _d
    };
    VALUE result;
    int failed;

    result = rb_sqlite3_protect_callback(rb_sqlite3_auth_protected, (VALUE)&args, &failed);

    if (failed) { return SQLITE_DENY; }

    return FIX2INT(result);
}

/* call-seq: set_authorizer = auth
 *
 * Set the authorizer for this database.  +auth+ must respond to +call+, and
 * +call+ must take 5 arguments.
 *
 * Installs (or removes) a block that will be invoked for every access
 * to the database. If the block returns 0 (or +true+), the statement
 * is allowed to proceed. Returning 1 or false causes an authorization error to
 * occur, and returning 2 or nil causes the access to be silently denied.
 */
static VALUE
set_authorizer(VALUE self, VALUE authorizer)
{
    sqlite3RubyPtr ctx;
    int status;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    status = sqlite3_set_authorizer(
                 ctx->db, NIL_P(authorizer) ? NULL : rb_sqlite3_auth, (void *)ctx
             );

    CHECK(ctx->db, status);

    RB_OBJ_WRITE(self, &ctx->authorizer, authorizer);

    return self;
}

/* call-seq: db.busy_timeout=(ms)
 *
 * Indicates that if a request for a resource terminates because that
 * resource is busy, SQLite should sleep and retry for up to the indicated
 * number of milliseconds. By default, SQLite does not retry
 * busy resources. To restore the default behavior, send 0 as the
 * +ms+ parameter.
 *
 * The calling thread holds the GVL while SQLite sleeps and retries: other
 * Ruby threads don't run during the wait, and interrupts such as
 * Thread#raise, Thread#kill, Timeout.timeout or Ctrl-C take effect only once
 * the wait ends. In particular, another thread of the same process that holds
 * the lock can't run to release it, so the wait ends in SQLite3::BusyException
 * after the full timeout. See #busy_handler_timeout= for a wait that lets
 * other threads run.
 *
 * See also the mutually exclusive #busy_handler.
 */
static VALUE
set_busy_timeout(VALUE self, VALUE timeout)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    CHECK(ctx->db, sqlite3_busy_timeout(ctx->db, (int)NUM2INT(timeout)));

    return self;
}

/* call-seq: db.extended_result_codes = true
 *
 * Enable extended result codes in SQLite.  These result codes allow for more
 * detailed exception reporting, such a which type of constraint is violated.
 */
static VALUE
set_extended_result_codes(VALUE self, VALUE enable)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    CHECK(ctx->db, sqlite3_extended_result_codes(ctx->db, RTEST(enable) ? 1 : 0));

    return self;
}

typedef struct {
    VALUE comparator;
    int a_len;
    const void *a;
    int b_len;
    const void *b;
    int comparison;
} rb_comparator_args_t;

static VALUE
rb_comparator_protected(VALUE comparator_args_value)
{
    rb_comparator_args_t *args = (rb_comparator_args_t *)comparator_args_value;
    VALUE a_str;
    VALUE b_str;
    VALUE comparison;
    rb_encoding *internal_encoding;

    internal_encoding = rb_default_internal_encoding();

    a_str = rb_str_new((const char *)args->a, args->a_len);
    b_str = rb_str_new((const char *)args->b, args->b_len);

    rb_enc_associate_index(a_str, rb_utf8_encindex());
    rb_enc_associate_index(b_str, rb_utf8_encindex());

    if (internal_encoding) {
        a_str = rb_str_export_to_enc(a_str, internal_encoding);
        b_str = rb_str_export_to_enc(b_str, internal_encoding);
    }

    comparison = rb_funcall(args->comparator, rb_intern("compare"), 2, a_str, b_str);

    args->comparison = NUM2INT(comparison);

    return Qnil;
}

int
rb_comparator_func(void *ctx, int a_len, const void *a, int b_len, const void *b)
{
    rb_comparator_args_t args = { .comparator = (VALUE)ctx, .a_len = a_len, .a = a, .b_len = b_len, .b = b };
    int failed;

    rb_sqlite3_protect_callback(rb_comparator_protected, (VALUE)&args, &failed);

    /* sqlite has no way to report a comparator error */
    return failed ? 0 : args.comparison;
}

static int
push_hash_value(VALUE UNUSED(key), VALUE value, VALUE ary)
{
    rb_ary_push(ary, value);
    return ST_CONTINUE;
}

/* call-seq: db.collation(name, comparator)
 *
 * Add a collation with name +name+, and a +comparator+ object.  The
 * +comparator+ object should implement a method called "compare" that takes
 * two parameters and returns an integer less than, equal to, or greater than
 * 0.
 */
static VALUE
collation(VALUE self, VALUE name, VALUE comparator)
{
    sqlite3RubyPtr ctx;
    VALUE registry, key, comparators;
    char *key_ptr;
    long i;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    /* sqlite holds a raw pointer to the comparator, so keep it alive and
     * unmoved. The registry is private because callers can mutate the public
     * @collations hash, and the snapshot is an array so database_mark can pin
     * it without iterating a hash. sqlite matches collation names without
     * regard to ASCII case, so the registry does too. The key and registry
     * are prepared before sqlite takes the pointer, and the snapshot is
     * published before the public hash, whose write can raise. */
    key = rb_str_new_cstr(StringValuePtr(name));
    key_ptr = RSTRING_PTR(key);
    for (i = 0; i < RSTRING_LEN(key); i++) {
        if (key_ptr[i] >= 'A' && key_ptr[i] <= 'Z') { key_ptr[i] += 'a' - 'A'; }
    }
    if (!rb_ivar_defined(self, rb_intern("-collations"))) {
        rb_iv_set(self, "-collations", rb_hash_new());
    }
    registry = rb_iv_get(self, "-collations");

    CHECK(ctx->db, sqlite3_create_collation(
              ctx->db,
              RSTRING_PTR(name),
              SQLITE_UTF8,
              (void *)comparator,
              NIL_P(comparator) ? NULL : rb_comparator_func));

    rb_hash_aset(registry, key, comparator);
    comparators = rb_ary_new();
    rb_hash_foreach(registry, push_hash_value, comparators);
    RB_OBJ_WRITE(self, &ctx->collations, comparators);

    rb_hash_aset(rb_iv_get(self, "@collations"), name, comparator);

    return self;
}

#ifdef HAVE_SQLITE3_LOAD_EXTENSION
static VALUE
load_extension_internal(VALUE self, VALUE file)
{
    sqlite3RubyPtr ctx;
    int status;
    char *errMsg;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    status = sqlite3_load_extension(ctx->db, StringValuePtr(file), 0, &errMsg);

    CHECK_MSG(ctx->db, status, errMsg);

    return self;
}
#endif

#if defined(HAVE_SQLITE3_ENABLE_LOAD_EXTENSION) && defined(HAVE_SQLITE3_LOAD_EXTENSION)
/* call-seq: db.enable_load_extension(onoff)
 *
 * Enable or disable extension loading.
 */
static VALUE
enable_load_extension(VALUE self, VALUE onoff)
{
    sqlite3RubyPtr ctx;
    int onoffparam;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    if (Qtrue == onoff) {
        onoffparam = 1;
    } else if (Qfalse == onoff) {
        onoffparam = 0;
    } else {
        onoffparam = (int)NUM2INT(onoff);
    }

    CHECK(ctx->db, sqlite3_enable_load_extension(ctx->db, onoffparam));

    return self;
}
#endif

/* call-seq: db.transaction_active?
 *
 * Returns +true+ if there is a transaction active, and +false+ otherwise.
 *
 */
static VALUE
transaction_active_p(VALUE self)
{
    sqlite3RubyPtr ctx;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    return sqlite3_get_autocommit(ctx->db) ? Qfalse : Qtrue;
}

typedef struct {
    VALUE callback_ary;
    VALUE (*build_row)(VALUE);
} rb_sqlite3_exec_batch_t;

typedef struct {
    VALUE callback_ary;
    int count;
    char **data;
    char **columns;
} rb_sqlite3_exec_row_t;

static VALUE
hash_callback_protected(VALUE row_value)
{
    rb_sqlite3_exec_row_t *row = (rb_sqlite3_exec_row_t *)row_value;
    VALUE new_hash = rb_hash_new();
    int i;

    for (i = 0; i < row->count; i++) {
        if (row->data[i] == NULL) {
            rb_hash_aset(new_hash, rb_str_new_cstr(row->columns[i]), Qnil);
        } else {
            rb_hash_aset(new_hash, rb_str_new_cstr(row->columns[i]), rb_str_new_cstr(row->data[i]));
        }
    }

    rb_ary_push(row->callback_ary, new_hash);

    return Qnil;
}

static VALUE
regular_callback_protected(VALUE row_value)
{
    rb_sqlite3_exec_row_t *row = (rb_sqlite3_exec_row_t *)row_value;
    VALUE new_ary = rb_ary_new();
    int i;

    for (i = 0; i < row->count; i++) {
        if (row->data[i] == NULL) {
            rb_ary_push(new_ary, Qnil);
        } else {
            rb_ary_push(new_ary, rb_str_new_cstr(row->data[i]));
        }
    }

    rb_ary_push(row->callback_ary, new_ary);

    return Qnil;
}

static int
exec_batch_callback_function(void *batch_ptr, int count, char **data, char **columns)
{
    rb_sqlite3_exec_batch_t *batch = (rb_sqlite3_exec_batch_t *)batch_ptr;
    rb_sqlite3_exec_row_t row = { .callback_ary = batch->callback_ary, .count = count, .data = data, .columns = columns };
    int failed;

    rb_sqlite3_protect_callback(batch->build_row, (VALUE)&row, &failed);

    return failed;
}


/* Is invoked by calling db.execute_batch2(sql, &block)
 *
 * Executes all statements in a given string separated by semicolons.
 * If a query is made, all values returned are strings
 * (except for 'NULL' values which return nil),
 * so the user may parse values with a block.
 * If no query is made, an empty array will be returned.
 */
static VALUE
exec_batch(VALUE self, VALUE sql, VALUE results_as_hash)
{
    sqlite3RubyPtr ctx;
    int status;
    VALUE callback_ary = rb_ary_new();
    rb_sqlite3_exec_batch_t batch = {
        .callback_ary = callback_ary,
        .build_row = results_as_hash == Qtrue ? hash_callback_protected : regular_callback_protected
    };
    rb_sqlite3_callback_frame_t frame;
    int callback_state;
    const char *sql_cstr;
    char *errMsg;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    sql = rb_str_new_frozen(StringValue(sql));
    sql_cstr = RSTRING_PTR(sql);
    timespecclear(&ctx->stmt_deadline);

    rb_sqlite3_push_callback_frame(&frame);
    status = sqlite3_exec(ctx->db, sql_cstr, exec_batch_callback_function, (void *)&batch, &errMsg);
    RB_GC_GUARD(sql);

    if ((callback_state = rb_sqlite3_pop_callback_frame(&frame))) {
        sqlite3_free(errMsg);
        rb_jump_tag(callback_state);
    }

    CHECK_MSG(ctx->db, status, errMsg);

    return callback_ary;
}

/* call-seq: db.db_filename(database_name)
 *
 * Returns the file associated with +database_name+.  Can return nil or an
 * empty string if the database is temporary, or in-memory.
 */
static VALUE
db_filename(VALUE self, VALUE db_name)
{
    sqlite3RubyPtr ctx;
    const char *fname;
    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    fname = sqlite3_db_filename(ctx->db, StringValueCStr(db_name));

    if (fname) { return SQLITE3_UTF8_STR_NEW2(fname); }
    return Qnil;
}

#ifdef HAVE_SQLITE3_SERIALIZE
/* call-seq: db.serialize(database_name = "main")
 *
 * Serialize the database into a binary string.
 *
 * [database_name]  The name of the database to serialize. The default value
 *                  is +main+ which is the main database file. For ATTACHed
 *                  databases, use the name given in the ATTACH statement.
 *
 * Returns the contents of the database as a binary string. For an ordinary
 * on-disk database file, this is just a copy of the disk file. For an
 * in-memory database or a "TEMP" database, this is the same sequence of bytes
 * which would be written to disk if that database were backed up to disk.
 *
 * Raises SQLite3::IOException if SQLite reads the first page of the database
 * but cannot read a later page, and NoMemoryError if SQLite cannot allocate
 * memory for the copy. With SQLite before 3.55.0, this method raises no error
 * and returns the image with the unreadable pages filled with zeros.
 *
 * Note: This method will only be defined if SQLite was compiled without
 * +SQLITE_OMIT_DESERIALIZE+.
 *
 * See also: https://www.sqlite.org/c3ref/serialize.html
 */
static VALUE
serialize(int argc, VALUE *argv, VALUE self)
{
    sqlite3RubyPtr ctx;
    VALUE db_name;
    const char *zSchema;
    sqlite3_int64 size;
    unsigned char *data;
    VALUE result;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    rb_scan_args(argc, argv, "01", &db_name);

    zSchema = NIL_P(db_name) ? NULL : StringValueCStr(db_name);

    data = sqlite3_serialize(ctx->db, zSchema, &size, 0);

    if (data == NULL && size < 0) {
        rb_raise(rb_path2class("SQLite3::Exception"), "unable to serialize database \"%s\"",
                 zSchema ? zSchema : "main");
    }
    if (data == NULL && size > 0) {
        /* SQLite returns NULL for both a failed allocation and a failed page read,
         * and sets no error code. Allocating again tells the two apart. A page
         * read that fails for lack of memory is reported as an I/O error. */
        void *probe = sqlite3_malloc64((sqlite3_uint64)size);
        if (probe == NULL) {
            rb_raise(rb_eNoMemError, "failed to allocate %lld bytes for serialization", (long long)size);
        }
        sqlite3_free(probe);

        VALUE error = rb_exc_new_str(rb_path2class("SQLite3::IOException"),
                                     rb_sprintf("unable to serialize database \"%s\": failed to read a page",
                                                zSchema ? zSchema : "main"));
        rb_iv_set(error, "@code", INT2FIX(SQLITE_IOERR));
        rb_exc_raise(error);
    }

    result = rb_str_new((const char *)data, (long)size);
    sqlite3_free(data);

    return result;
}
#endif

#ifdef HAVE_SQLITE3_DESERIALIZE
/* call-seq: db.deserialize(data, database_name = "main")
 *
 * Deserialize a binary string into the database. The database is replaced with
 * the contents of the serialized data.
 *
 * [data]           A binary string containing the serialized database content.
 *                  This is typically obtained from a prior call to #serialize.
 *
 * [database_name]  The name of the database to replace. The default value is
 *                  +main+ which is the main database file. For ATTACHed
 *                  databases, use the name given in the ATTACH statement.
 *
 * Raises SQLite3::BusyException if the database has an open read or write
 * transaction, including one held by an unfinished statement, or is involved in
 * a backup.
 *
 * Deserializing into a database backed by a file detaches the connection from
 * that file. The file is left unchanged, and #filename(database_name) returns an
 * empty string afterwards.
 *
 * ⚠ An image of a database in WAL mode deserializes without error, but later
 * statements, even <tt>SELECT 1</tt>, raise SQLite3::CantOpenException. Rails
 * enables WAL mode by default.
 *
 * ⚠ Deserializing untrusted data carries the same risks as opening an untrusted
 * database file. See https://www.sqlite.org/security.html
 *
 * Note: This method will only be defined if the loaded SQLite is version 3.54.0
 * or later and was compiled without +SQLITE_OMIT_DESERIALIZE+. Older versions do
 * not raise SQLite3::BusyException; they free memory that an unfinished statement
 * still uses.
 *
 * See also: https://www.sqlite.org/c3ref/deserialize.html
 */
static VALUE
deserialize(int argc, VALUE *argv, VALUE self)
{
    sqlite3RubyPtr ctx;
    VALUE data, db_name;
    const char *zSchema;
    unsigned char *pData;
    sqlite3_int64 szDb, szBuf;
    int status;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_OPEN_DB(ctx);

    rb_scan_args(argc, argv, "11", &data, &db_name);

    StringValue(data);
    zSchema = NIL_P(db_name) ? NULL : StringValueCStr(db_name);
    szDb = RSTRING_LEN(data);

#ifdef HAVE_SQLITE3_BACKUP_INIT
    /* SQLite refuses to deserialize into a backup's source, but not into its destination. */
    if (ctx->backups) {
        rb_raise(rb_path2class("SQLite3::BusyException"),
                 "cannot deserialize while a backup to this connection is unfinished");
    }
#endif

    /* SQLite's docs advise padding the buffer with about 20 extra bytes, because a maliciously
     * malformed image may make SQLite read past its end. See https://www.sqlite.org/c3ref/deserialize.html
     *
     * With SQLITE_DESERIALIZE_RESIZEABLE set, SQLite copies pages out of the buffer with bounds
     * checks instead of reading it in place, so the padding is defensive. It also keeps the
     * allocation nonzero for an empty string, for which sqlite3_malloc64(0) returns NULL.
     */
    szBuf = szDb + 20;
    pData = sqlite3_malloc64(szBuf);
    if (pData == NULL) {
        rb_raise(rb_eNoMemError, "failed to allocate %lld bytes for deserialization", (long long)szBuf);
    }
    memcpy(pData, RSTRING_PTR(data), (size_t)szDb);
    memset(pData + szDb, 0, (size_t)(szBuf - szDb));

    /* sqlite3_deserialize runs the trace and authorizer callbacks, which must not
     * start a backup to this connection. The callbacks cannot raise through it. */
    ctx->deserializing++;
    status = sqlite3_deserialize(ctx->db, zSchema, pData, szDb, szDb,
                                 SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_RESIZEABLE);
    ctx->deserializing--;

    CHECK(ctx->db, status);

    return self;
}
#endif

static VALUE
rb_sqlite3_open16(VALUE self, VALUE file)
{
    int status;
    sqlite3RubyPtr ctx;

    TypedData_Get_Struct(self, sqlite3Ruby, &database_type, ctx);
    REQUIRE_CLOSED_DB(ctx);

#if defined TAINTING_SUPPORT
#if defined StringValueCStr
    StringValuePtr(file);
    rb_check_safe_obj(file);
#else
    Check_SafeStr(file);
#endif
#endif

    // sqlite3_open16 implicitly uses flags (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
    // see https://www.sqlite.org/capi3ref.html#sqlite3_open
    // so we do not ever set SQLITE3_RB_DATABASE_READONLY in ctx->flags
    status = sqlite3_open16(utf16_string_value_ptr(file), &ctx->db);

    if (status != SQLITE_OK) {
        char *msg = sqlite3_mprintf("%s", sqlite3_errmsg(ctx->db));
        sqlite3_close_v2(ctx->db);
        ctx->db = NULL;
        CHECK_MSG(ctx->db, status, msg);
    }

    return INT2NUM(status);
}

void
init_sqlite3_database(void)
{
#if 0
    VALUE mSqlite3 = rb_define_module("SQLite3");
#endif
    cSqlite3Database = rb_define_class_under(mSqlite3, "Database", rb_cObject);

    rb_define_alloc_func(cSqlite3Database, allocate);
    rb_define_private_method(cSqlite3Database, "open_v2", rb_sqlite3_open_v2, 3);
    rb_define_private_method(cSqlite3Database, "open16", rb_sqlite3_open16, 1);
    rb_define_method(cSqlite3Database, "collation", collation, 2);
    rb_define_method(cSqlite3Database, "close", sqlite3_rb_close, 0);
    rb_define_private_method(cSqlite3Database, "discard", sqlite3_rb_discard, 0);
    rb_define_method(cSqlite3Database, "closed?", closed_p, 0);
    rb_define_method(cSqlite3Database, "total_changes", total_changes, 0);
    rb_define_method(cSqlite3Database, "trace", trace, -1);
    rb_define_method(cSqlite3Database, "last_insert_row_id", last_insert_row_id, 0);
    rb_define_method(cSqlite3Database, "define_function", define_function, 1);
    rb_define_method(cSqlite3Database, "define_function_with_flags", define_function_with_flags, 2);
    /* public "define_aggregator" is now a shim around define_aggregator2
     * implemented in Ruby */
    rb_define_private_method(cSqlite3Database, "define_aggregator2", rb_sqlite3_define_aggregator2, 2);
    rb_define_private_method(cSqlite3Database, "disable_quirk_mode", rb_sqlite3_disable_quirk_mode, 0);
    rb_define_method(cSqlite3Database, "interrupt", interrupt, 0);
    rb_define_method(cSqlite3Database, "errmsg", errmsg, 0);
    rb_define_method(cSqlite3Database, "errcode", errcode_, 0);
    rb_define_method(cSqlite3Database, "complete?", complete_p, 1);
    rb_define_method(cSqlite3Database, "changes", changes, 0);
    rb_define_method(cSqlite3Database, "authorizer=", set_authorizer, 1);
    rb_define_method(cSqlite3Database, "busy_handler", busy_handler, -1);
    rb_define_method(cSqlite3Database, "busy_timeout=", set_busy_timeout, 1);
#ifndef SQLITE_OMIT_PROGRESS_CALLBACK
    rb_define_method(cSqlite3Database, "statement_timeout=", set_statement_timeout, 1);
#endif
    rb_define_method(cSqlite3Database, "extended_result_codes=", set_extended_result_codes, 1);
    rb_define_method(cSqlite3Database, "transaction_active?", transaction_active_p, 0);
    rb_define_private_method(cSqlite3Database, "exec_batch", exec_batch, 2);
    rb_define_private_method(cSqlite3Database, "db_filename", db_filename, 1);

#ifdef HAVE_SQLITE3_LOAD_EXTENSION
    rb_define_private_method(cSqlite3Database, "load_extension_internal", load_extension_internal, 1);
#ifdef HAVE_SQLITE3_ENABLE_LOAD_EXTENSION
    rb_define_method(cSqlite3Database, "enable_load_extension", enable_load_extension, 1);
#endif
#endif

#ifdef HAVE_SQLITE3_SERIALIZE
    rb_define_method(cSqlite3Database, "serialize", serialize, -1);
#endif

#ifdef HAVE_SQLITE3_DESERIALIZE
    /* Before 3.54.0, sqlite3_deserialize frees memory that an unfinished statement still uses. */
    if (sqlite3_libversion_number() >= 3054000) {
        rb_define_method(cSqlite3Database, "deserialize", deserialize, -1);
    }
#endif

    rb_sqlite3_aggregator_init();
}

#ifdef _MSC_VER
#pragma warning( pop )
#endif
