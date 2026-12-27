#include <limits.h>
#include <stdatomic.h>
#include <string.h>
#include <erl_nif.h>
#include <sqlite3.h>

static ERL_NIF_TERM am_ok;
static ERL_NIF_TERM am_nil;
static ERL_NIF_TERM am_true;
static ERL_NIF_TERM am_false;
static ERL_NIF_TERM am_system_error;
static ERL_NIF_TERM am_error;
static ERL_NIF_TERM am_done;
static ERL_NIF_TERM am_rows;

static ErlNifResourceType *connection_t;
static ErlNifResourceType *db_t;
static ErlNifResourceType *stmt_t;

typedef struct sqlite_nif_stmt sqlite_nif_stmt;

typedef struct
{
    sqlite3 *sqlite;
    _Atomic(sqlite_nif_stmt *) pending;
} sqlite_nif;

// The public handle releases its connection on close. Live statements
// retain the connection independently, even if the closed handle survives.
typedef struct
{
    sqlite_nif *db;
} db_resource;

struct sqlite_nif_stmt
{
    sqlite3_stmt *sqlite;
    sqlite_nif *db;
    sqlite_nif_stmt *next;
};

typedef struct
{
    sqlite_nif_stmt *stmt;
} stmt_resource;

// Callers provide exclusive access. GC can run on another scheduler, so it
// hands abandoned statements to the next dirty call or connection teardown.
static void
finalize_pending(sqlite_nif *db)
{
    sqlite_nif_stmt *stmt = atomic_exchange(&db->pending, NULL);
    while (stmt)
    {
        sqlite_nif_stmt *next = stmt->next;
        sqlite3_finalize(stmt->sqlite);
        enif_free(stmt);
        stmt = next;
    }
}

static void
finalize_pending_if_dirty(sqlite_nif *db)
{
    if (atomic_load(&db->pending) && enif_thread_type() != ERL_NIF_THR_NORMAL_SCHEDULER)
        finalize_pending(db);
}

static void
connection_destructor(ErlNifEnv *env, void *arg)
{
    sqlite_nif *db = arg;
    finalize_pending(db);
    if (db->sqlite)
        sqlite3_close_v2(db->sqlite);
}

static void
db_type_destructor(ErlNifEnv *env, void *arg)
{
    db_resource *resource = arg;
    if (resource->db)
        enif_release_resource(resource->db);
}

static void
stmt_type_destructor(ErlNifEnv *env, void *arg)
{
    stmt_resource *resource = arg;
    sqlite_nif_stmt *stmt = resource->stmt;
    if (!stmt)
        return;

    sqlite_nif *db = stmt->db;
    stmt->next = atomic_load(&db->pending);
    while (!atomic_compare_exchange_weak(&db->pending, &stmt->next, stmt))
        continue;
    enif_release_resource(db);
}

static sqlite_nif *
get_db(ErlNifEnv *env, ERL_NIF_TERM term)
{
    db_resource *resource;
    if (!enif_get_resource(env, term, db_t, (void **)&resource) || !resource->db)
        return NULL;
    finalize_pending_if_dirty(resource->db);
    return resource->db;
}

static sqlite_nif_stmt *
get_stmt(ErlNifEnv *env, ERL_NIF_TERM term)
{
    stmt_resource *resource;
    if (!enif_get_resource(env, term, stmt_t, (void **)&resource))
        return NULL;

    sqlite_nif_stmt *stmt = resource->stmt;
    if (!stmt || !stmt->db->sqlite)
        return NULL;
    finalize_pending_if_dirty(stmt->db);
    return stmt;
}

static int
on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info)
{
    am_ok = enif_make_atom(env, "ok");
    am_nil = enif_make_atom(env, "nil");
    am_true = enif_make_atom(env, "true");
    am_false = enif_make_atom(env, "false");
    am_system_error = enif_make_atom(env, "system_error");
    am_error = enif_make_atom(env, "error");
    am_done = enif_make_atom(env, "done");
    am_rows = enif_make_atom(env, "rows");

    connection_t = enif_open_resource_type(env, "sqlite_nif", "connection", connection_destructor, ERL_NIF_RT_CREATE, NULL);
    if (!connection_t)
        return -1;

    db_t = enif_open_resource_type(env, "sqlite_nif", "db", db_type_destructor, ERL_NIF_RT_CREATE, NULL);
    if (!db_t)
        return -1;

    stmt_t = enif_open_resource_type(env, "sqlite_nif", "stmt", stmt_type_destructor, ERL_NIF_RT_CREATE, NULL);
    if (!stmt_t)
        return -1;

    return 0;
}

static ERL_NIF_TERM
make_binary(ErlNifEnv *env, const void *bytes, size_t size)
{
    if (size && !bytes)
        return enif_raise_exception(env, am_system_error);

    ERL_NIF_TERM bin;
    unsigned char *data = enif_make_new_binary(env, size, &bin);
    if (size)
    {
        if (!data)
            return enif_raise_exception(env, am_system_error);
        memcpy(data, bytes, size);
    }
    return bin;
}

static ERL_NIF_TERM
make_string(ErlNifEnv *env, const char *str)
{
    if (!str)
        return enif_raise_exception(env, am_system_error);
    return make_binary(env, str, strlen(str));
}

static ERL_NIF_TERM
sqlite_result(ErlNifEnv *env, sqlite3 *db, int rc)
{
    if (rc == SQLITE_OK)
        return am_ok;

    const char *msg = db && sqlite3_errcode(db) == rc ? sqlite3_errmsg(db) : sqlite3_errstr(rc);
    ERL_NIF_TERM reason = make_string(env, msg);
    if (enif_is_exception(env, reason))
        return reason;
    return enif_make_tuple3(env, am_error, enif_make_int(env, rc), reason);
}

// The Elixir wrapper appends one terminator. An earlier NUL would silently
// change the path, SQL, or parameter name that SQLite sees.
static int
get_string(ErlNifEnv *env, ERL_NIF_TERM term, ErlNifBinary *bin)
{
    return enif_inspect_iolist_as_binary(env, term, bin) &&
           bin->size > 0 && bin->size <= INT_MAX && bin->data[bin->size - 1] == 0 &&
           !memchr(bin->data, 0, bin->size - 1);
}

static ERL_NIF_TERM
sqlite_nif_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    ErlNifBinary path;
    int flags;
    if (!get_string(env, argv[0], &path) || !enif_get_int(env, argv[1], &flags))
        return enif_make_badarg(env);

    sqlite_nif *db = enif_alloc_resource(connection_t, sizeof(*db));
    if (!db)
        return enif_raise_exception(env, am_system_error);

    db->sqlite = NULL;
    atomic_init(&db->pending, NULL);
    int rc = sqlite3_open_v2((const char *)path.data, &db->sqlite, flags, NULL);
    if (rc != SQLITE_OK)
    {
        ERL_NIF_TERM error = sqlite_result(env, db->sqlite, rc);
        enif_release_resource(db);
        return error;
    }

    db_resource *resource = enif_alloc_resource(db_t, sizeof(*resource));
    if (!resource)
    {
        enif_release_resource(db);
        return enif_raise_exception(env, am_system_error);
    }

    resource->db = db;
    ERL_NIF_TERM result = enif_make_resource(env, resource);
    enif_release_resource(resource);
    return result;
}

static ERL_NIF_TERM
sqlite_nif_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    db_resource *resource;
    if (!enif_get_resource(env, argv[0], db_t, (void **)&resource))
        return enif_make_badarg(env);

    sqlite_nif *db = resource->db;
    if (!db)
        return am_ok;

    finalize_pending(db);
    int rc = sqlite3_close_v2(db->sqlite);
    if (rc != SQLITE_OK)
        return sqlite_result(env, db->sqlite, rc);
    db->sqlite = NULL;
    resource->db = NULL;
    enif_release_resource(db);
    return am_ok;
}

static ERL_NIF_TERM
sqlite_nif_interrupt(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    // Interrupt may overlap a running query, so it must not drain the queue.
    db_resource *resource;
    if (!enif_get_resource(env, argv[0], db_t, (void **)&resource) || !resource->db)
        return enif_make_badarg(env);

    sqlite3_interrupt(resource->db->sqlite);
    return am_ok;
}

static ERL_NIF_TERM
sqlite_nif_prepare(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    ErlNifBinary sql;
    unsigned int flags;
    if (!enif_inspect_binary(env, argv[1], &sql) || !sql.size || sql.size > INT_MAX ||
        memchr(sql.data, 0, sql.size) || !enif_get_uint(env, argv[2], &flags))
        return enif_make_badarg(env);

    sqlite3_stmt *prepared = NULL;
    int rc = sqlite3_prepare_v3(db->sqlite, (const char *)sql.data, (int)sql.size, flags, &prepared, NULL);
    if (rc != SQLITE_OK)
        return sqlite_result(env, db->sqlite, rc);
    if (!prepared) // Whitespace, comments, or empty statements.
        return enif_make_badarg(env);

    sqlite_nif_stmt *stmt = enif_alloc(sizeof(*stmt));
    if (!stmt)
    {
        sqlite3_finalize(prepared);
        return enif_raise_exception(env, am_system_error);
    }

    stmt_resource *resource = enif_alloc_resource(stmt_t, sizeof(*resource));
    if (!resource)
    {
        enif_free(stmt);
        sqlite3_finalize(prepared);
        return enif_raise_exception(env, am_system_error);
    }

    enif_keep_resource(db);
    *stmt = (sqlite_nif_stmt){.sqlite = prepared, .db = db};
    resource->stmt = stmt;
    ERL_NIF_TERM result = enif_make_resource(env, resource);
    enif_release_resource(resource);
    return result;
}

static ERL_NIF_TERM
sqlite_nif_finalize(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    stmt_resource *resource;
    if (!enif_get_resource(env, argv[0], stmt_t, (void **)&resource))
        return enif_make_badarg(env);

    sqlite_nif_stmt *stmt = resource->stmt;
    if (!stmt)
        return am_ok;

    sqlite_nif *db = stmt->db;
    finalize_pending(db);
    int rc = sqlite3_finalize(stmt->sqlite);
    ERL_NIF_TERM result = sqlite_result(env, db->sqlite, rc);
    resource->stmt = NULL;
    enif_free(stmt);
    enif_release_resource(db);
    return result;
}

// With no statement, validate a value without changing the bindings.
static int
bind_value(ErlNifEnv *env, sqlite3_stmt *stmt, int index, int type, ERL_NIF_TERM value)
{
    switch (type)
    {
    case SQLITE_NULL:
        return stmt ? sqlite3_bind_null(stmt, index) : SQLITE_OK;
    case SQLITE_INTEGER:
    {
        ErlNifSInt64 integer;
        if (!enif_get_int64(env, value, &integer))
            return SQLITE_MISMATCH;
        return stmt ? sqlite3_bind_int64(stmt, index, integer) : SQLITE_OK;
    }
    case SQLITE_FLOAT:
    {
        double number;
        if (!enif_get_double(env, value, &number))
            return SQLITE_MISMATCH;
        return stmt ? sqlite3_bind_double(stmt, index, number) : SQLITE_OK;
    }
    case SQLITE_TEXT:
    case SQLITE_BLOB:
    {
        if (!stmt)
            return enif_is_binary(env, value) ? SQLITE_OK : SQLITE_MISMATCH;

        ErlNifBinary bin;
        if (!enif_inspect_binary(env, value, &bin))
            return SQLITE_MISMATCH;
        // A NULL pointer would bind SQL NULL even with a length of zero.
        const char *data = bin.size ? (const char *)bin.data : "";
        if (type == SQLITE_TEXT)
            return sqlite3_bind_text64(stmt, index, data, bin.size, SQLITE_TRANSIENT, SQLITE_UTF8);
        return sqlite3_bind_blob64(stmt, index, data, bin.size, SQLITE_TRANSIENT);
    }
    default:
        return SQLITE_MISMATCH;
    }
}

static ERL_NIF_TERM
bind_one(ErlNifEnv *env, const ERL_NIF_TERM argv[], int type)
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int index;
    if (!enif_get_int(env, argv[1], &index))
        return enif_make_badarg(env);
    // SQLite subtracts one from the index before checking the range.
    if (index <= 0)
        return sqlite_result(env, NULL, SQLITE_RANGE);

    ERL_NIF_TERM value = type == SQLITE_NULL ? am_nil : argv[2];
    int rc = bind_value(env, stmt->sqlite, index, type, value);
    if (rc == SQLITE_MISMATCH)
        return enif_make_badarg(env);
    return sqlite_result(env, stmt->db->sqlite, rc);
}

static ERL_NIF_TERM
sqlite_nif_bind_text(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    return bind_one(env, argv, SQLITE_TEXT);
}

static ERL_NIF_TERM
sqlite_nif_bind_blob(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    return bind_one(env, argv, SQLITE_BLOB);
}

static ERL_NIF_TERM
sqlite_nif_bind_integer(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    return bind_one(env, argv, SQLITE_INTEGER);
}

static ERL_NIF_TERM
sqlite_nif_bind_float(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    return bind_one(env, argv, SQLITE_FLOAT);
}

static ERL_NIF_TERM
sqlite_nif_bind_null(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    return bind_one(env, argv, SQLITE_NULL);
}

static ERL_NIF_TERM
sqlite_nif_reset(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    return sqlite_result(env, stmt->db->sqlite, sqlite3_reset(stmt->sqlite));
}

static ERL_NIF_TERM
make_cell(ErlNifEnv *env, sqlite3_stmt *stmt, int idx)
{
    int type = sqlite3_column_type(stmt, idx);
    switch (type)
    {
    case SQLITE_INTEGER:
        return enif_make_int64(env, sqlite3_column_int64(stmt, idx));
    case SQLITE_FLOAT:
        return enif_make_double(env, sqlite3_column_double(stmt, idx));
    case SQLITE_TEXT:
    case SQLITE_BLOB:
    {
        sqlite3 *db = sqlite3_db_handle(stmt);
        const void *data = type == SQLITE_TEXT ? sqlite3_column_text(stmt, idx)
                                               : sqlite3_column_blob(stmt, idx);
        // SQLite can return NULL for both empty blobs and allocation failures.
        if (!data && (type == SQLITE_TEXT || sqlite3_errcode(db) == SQLITE_NOMEM))
            return enif_raise_exception(env, am_system_error);
        int size = sqlite3_column_bytes(stmt, idx);
        if (size < 0 || (size == 0 && sqlite3_errcode(db) == SQLITE_NOMEM))
            return enif_raise_exception(env, am_system_error);
        return make_binary(env, data, (size_t)size);
    }
    default:
        return am_nil;
    }
}

static ERL_NIF_TERM
make_row(ErlNifEnv *env, sqlite3_stmt *stmt)
{
    // SQLite can recompile a statement and change its shape during step.
    ERL_NIF_TERM row = enif_make_list(env, 0);
    for (int i = sqlite3_column_count(stmt) - 1; i >= 0; i--)
    {
        ERL_NIF_TERM cell = make_cell(env, stmt, i);
        if (enif_is_exception(env, cell))
            return cell;
        row = enif_make_list_cell(env, cell, row);
    }
    return row;
}

static ERL_NIF_TERM
sqlite_nif_step(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int rc = sqlite3_step(stmt->sqlite);
    if (rc == SQLITE_ROW)
    {
        ERL_NIF_TERM row = make_row(env, stmt->sqlite);
        if (enif_is_exception(env, row))
            sqlite3_reset(stmt->sqlite);
        return row;
    }

    sqlite3_reset(stmt->sqlite);
    return rc == SQLITE_DONE ? am_done : sqlite_result(env, stmt->db->sqlite, rc);
}

static ERL_NIF_TERM
fetch_rows(ErlNifEnv *env, sqlite_nif_stmt *stmt, int all, unsigned int steps)
{
    ERL_NIF_TERM rows = enif_make_list(env, 0);
    while (all || steps > 0)
    {
        int rc = sqlite3_step(stmt->sqlite);
        if (rc != SQLITE_ROW)
        {
            sqlite3_reset(stmt->sqlite);
            if (rc != SQLITE_DONE)
                return sqlite_result(env, stmt->db->sqlite, rc);
            return all ? rows : enif_make_tuple2(env, am_done, rows);
        }

        ERL_NIF_TERM row = make_row(env, stmt->sqlite);
        if (enif_is_exception(env, row))
        {
            sqlite3_reset(stmt->sqlite);
            return row;
        }
        rows = enif_make_list_cell(env, row, rows);
        if (!all)
            steps--;
    }
    return enif_make_tuple2(env, am_rows, rows);
}

static ERL_NIF_TERM
sqlite_nif_multi_step(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    unsigned int steps;
    if (!enif_get_uint(env, argv[1], &steps))
        return enif_make_badarg(env);
    return fetch_rows(env, stmt, 0, steps);
}

static ERL_NIF_TERM
sqlite_nif_fetch_all(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    return fetch_rows(env, stmt, 1, 0);
}

// With a NULL statement, check the row without changing any bindings.
static int
process_insert_row(ErlNifEnv *env, sqlite3_stmt *stmt, const ErlNifBinary *types, ERL_NIF_TERM row)
{
    for (size_t i = 0; i < types->size; i++)
    {
        ERL_NIF_TERM value;
        if (!enif_get_list_cell(env, row, &value, &row))
            return SQLITE_MISMATCH;

        int type = enif_is_identical(value, am_nil) ? SQLITE_NULL : types->data[i];
        int rc = bind_value(env, stmt, (int)i + 1, type, value);
        if (rc != SQLITE_OK)
            return rc;
    }

    return enif_is_empty_list(env, row) ? SQLITE_OK : SQLITE_MISMATCH;
}

static ERL_NIF_TERM
sqlite_nif_insert_all(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    ErlNifBinary types;
    if (!enif_inspect_binary(env, argv[1], &types) ||
        types.size != (size_t)sqlite3_bind_parameter_count(stmt->sqlite))
        return enif_make_badarg(env);

    for (size_t i = 0; i < types.size; i++)
        if (types.data[i] < SQLITE_INTEGER || types.data[i] > SQLITE_BLOB)
            return enif_make_badarg(env);

    // Validate the whole batch before executing the first row.
    ERL_NIF_TERM rows = argv[2], row;
    while (enif_get_list_cell(env, rows, &row, &rows))
        if (process_insert_row(env, NULL, &types, row) != SQLITE_OK)
            return enif_make_badarg(env);

    if (!enif_is_empty_list(env, rows))
        return enif_make_badarg(env);

    rows = argv[2];
    if (enif_is_empty_list(env, rows))
        return am_done;
    // A RETURNING clause would write the first row before step reports SQLITE_ROW.
    if (sqlite3_column_count(stmt->sqlite) != 0)
        return enif_make_badarg(env);

    int rc = sqlite3_reset(stmt->sqlite);
    if (rc != SQLITE_OK)
        return sqlite_result(env, stmt->db->sqlite, rc);

    while (enif_get_list_cell(env, rows, &row, &rows))
    {
        rc = process_insert_row(env, stmt->sqlite, &types, row);
        if (rc != SQLITE_OK)
        {
            ERL_NIF_TERM error = sqlite_result(env, stmt->db->sqlite, rc);
            sqlite3_clear_bindings(stmt->sqlite);
            return error;
        }

        rc = sqlite3_step(stmt->sqlite);
        int reset_rc = sqlite3_reset(stmt->sqlite);
        if (rc != SQLITE_DONE)
            return sqlite_result(env, stmt->db->sqlite, rc);
        if (reset_rc != SQLITE_OK)
            return sqlite_result(env, stmt->db->sqlite, reset_rc);
    }

    return am_done;
}

static ERL_NIF_TERM
sqlite_nif_changes64(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    sqlite_int64 changes = sqlite3_changes64(db->sqlite);
    return enif_make_int64(env, changes);
}

static ERL_NIF_TERM
sqlite_nif_total_changes64(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    sqlite_int64 total_changes = sqlite3_total_changes64(db->sqlite);
    return enif_make_int64(env, total_changes);
}

static ERL_NIF_TERM
sqlite_nif_clear_bindings(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int rc = sqlite3_clear_bindings(stmt->sqlite);
    return sqlite_result(env, stmt->db->sqlite, rc);
}

static ERL_NIF_TERM
sqlite_nif_enable_load_extension(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    int rc;
    if (enif_is_identical(argv[1], am_true))
    {
        rc = sqlite3_enable_load_extension(db->sqlite, 1);
    }
    else if (enif_is_identical(argv[1], am_false))
    {
        rc = sqlite3_enable_load_extension(db->sqlite, 0);
    }
    else
    {
        return enif_make_badarg(env);
    }

    return sqlite_result(env, db->sqlite, rc);
}

static ERL_NIF_TERM
sqlite_nif_sql(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    const char *sql = sqlite3_sql(stmt->sqlite);
    return make_string(env, sql);
}

static ERL_NIF_TERM
sqlite_nif_expanded_sql(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    char *sql = sqlite3_expanded_sql(stmt->sqlite);
    ERL_NIF_TERM bin = make_string(env, sql);
    sqlite3_free(sql);
    return bin;
}

static ERL_NIF_TERM
sqlite_nif_get_autocommit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    int autocommit = sqlite3_get_autocommit(db->sqlite);
    return enif_make_int(env, autocommit);
}

static ERL_NIF_TERM
sqlite_nif_last_insert_rowid(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    sqlite3_int64 last_insert_rowid = sqlite3_last_insert_rowid(db->sqlite);
    return enif_make_int64(env, last_insert_rowid);
}

static ERL_NIF_TERM
sqlite_nif_memory_used(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite3_int64 memory_used = sqlite3_memory_used();
    return enif_make_int64(env, memory_used);
}

static ERL_NIF_TERM
sqlite_nif_column_count(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int column_count = sqlite3_column_count(stmt->sqlite);
    return enif_make_int(env, column_count);
}

static ERL_NIF_TERM
sqlite_nif_column_name(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return enif_make_badarg(env);

    if (idx < 0 || idx >= sqlite3_column_count(stmt->sqlite))
        return enif_make_badarg(env);
    return make_string(env, sqlite3_column_name(stmt->sqlite, idx));
}

static ERL_NIF_TERM
sqlite_nif_column_names(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    ERL_NIF_TERM names = enif_make_list(env, 0);
    for (int i = sqlite3_column_count(stmt->sqlite) - 1; i >= 0; i--)
    {
        ERL_NIF_TERM name = make_string(env, sqlite3_column_name(stmt->sqlite, i));
        if (enif_is_exception(env, name))
            return name;
        names = enif_make_list_cell(env, name, names);
    }
    return names;
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_count(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int bind_parameter_count = sqlite3_bind_parameter_count(stmt->sqlite);
    return enif_make_int(env, bind_parameter_count);
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_index(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    ErlNifBinary name;
    if (!get_string(env, argv[1], &name))
        return enif_make_badarg(env);

    int idx = sqlite3_bind_parameter_index(stmt->sqlite, (const char *)name.data);
    return enif_make_int(env, idx);
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_name(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt = get_stmt(env, argv[0]);
    if (!stmt)
        return enif_make_badarg(env);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return enif_make_badarg(env);

    const char *name = sqlite3_bind_parameter_name(stmt->sqlite, idx);
    if (!name)
        return am_nil;

    return make_string(env, name);
}

static ERL_NIF_TERM
sqlite_nif_exec(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db = get_db(env, argv[0]);
    if (!db)
        return enif_make_badarg(env);

    ErlNifBinary sql;
    if (!get_string(env, argv[1], &sql))
        return enif_make_badarg(env);

    int rc = sqlite3_exec(db->sqlite, (char *)sql.data, NULL, NULL, NULL);
    return sqlite_result(env, db->sqlite, rc);
}

static ErlNifFunc nif_funcs[] = {
    {"dirty_io_open_nif", 2, sqlite_nif_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dirty_io_close_nif", 1, sqlite_nif_close, ERL_NIF_DIRTY_JOB_IO_BOUND},

    {"prepare_nif", 3, sqlite_nif_prepare, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"finalize_nif", 1, sqlite_nif_finalize, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"reset_nif", 1, sqlite_nif_reset, ERL_NIF_DIRTY_JOB_CPU_BOUND},

    {"bind_parameter_count", 1, sqlite_nif_bind_parameter_count, 0},
    {"bind_parameter_index_nif", 2, sqlite_nif_bind_parameter_index, 0},
    {"bind_parameter_name", 2, sqlite_nif_bind_parameter_name, 0},
    {"bind_text_nif", 3, sqlite_nif_bind_text, 0},
    {"bind_blob_nif", 3, sqlite_nif_bind_blob, 0},
    {"bind_integer_nif", 3, sqlite_nif_bind_integer, 0},
    {"bind_float_nif", 3, sqlite_nif_bind_float, 0},
    {"bind_null_nif", 2, sqlite_nif_bind_null, 0},
    {"clear_bindings_nif", 1, sqlite_nif_clear_bindings, 0},

    {"step_nif", 1, sqlite_nif_step, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"unsafe_step_nif", 1, sqlite_nif_step, 0},
    {"dirty_io_step_nif", 2, sqlite_nif_multi_step, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"step_nif", 2, sqlite_nif_multi_step, 0},
    {"exec_nif", 2, sqlite_nif_exec, ERL_NIF_DIRTY_JOB_IO_BOUND},

    {"get_autocommit", 1, sqlite_nif_get_autocommit, 0},

    {"interrupt", 1, sqlite_nif_interrupt, 0},

    {"dirty_io_fetch_all_nif", 1, sqlite_nif_fetch_all, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dirty_io_insert_all_nif", 3, sqlite_nif_insert_all, ERL_NIF_DIRTY_JOB_IO_BOUND},

    {"column_count", 1, sqlite_nif_column_count, 0},
    {"column_name", 2, sqlite_nif_column_name, 0},
    {"column_names", 1, sqlite_nif_column_names, 0},

    {"changes", 1, sqlite_nif_changes64, 0},
    {"total_changes", 1, sqlite_nif_total_changes64, 0},
    {"last_insert_rowid", 1, sqlite_nif_last_insert_rowid, 0},

    {"enable_load_extension_nif", 2, sqlite_nif_enable_load_extension, 0},

    {"sql", 1, sqlite_nif_sql, 0},
    {"expanded_sql", 1, sqlite_nif_expanded_sql, 0},

    {"memory_used", 0, sqlite_nif_memory_used, 0},
};

ERL_NIF_INIT(Elixir.SQLiteNIF, nif_funcs, on_load, NULL, NULL, NULL)
