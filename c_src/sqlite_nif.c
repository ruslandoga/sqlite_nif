#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <erl_nif.h>
#include <sqlite3.h>

static ERL_NIF_TERM am_ok;
static ERL_NIF_TERM am_error;
static ERL_NIF_TERM am_nil;
static ERL_NIF_TERM am_true;
static ERL_NIF_TERM am_false;
static ERL_NIF_TERM am_system_error;
static ERL_NIF_TERM am_badarg;
static ERL_NIF_TERM am_trailing_sql;
static ERL_NIF_TERM am_autocommit;
static ERL_NIF_TERM am_done;
static ERL_NIF_TERM am_rows;

static ErlNifResourceType *db_t;
static ErlNifResourceType *stmt_t;

typedef struct _db
{
    sqlite3 *sqlite;
} sqlite_nif;

typedef struct _stmt
{
    sqlite3_stmt *sqlite;
    sqlite_nif *db;
} sqlite_nif_stmt;

static void
db_type_destructor(ErlNifEnv *env, void *arg)
{
    sqlite_nif *db = (sqlite_nif *)arg;
    if (db->sqlite)
    {
        sqlite3_close_v2(db->sqlite);
        db->sqlite = NULL;
    }
}

static ERL_NIF_TERM
make_binary(ErlNifEnv *env, const unsigned char *bytes, size_t size)
{
    ERL_NIF_TERM bin;
    uint8_t *data = enif_make_new_binary(env, size, &bin);
    memcpy(data, bytes, size);
    return bin;
}

static ERL_NIF_TERM
make_errmsg(ErlNifEnv *env, sqlite3 *sqlite)
{
    const char *msg = sqlite3_errmsg(sqlite);
    return msg ? make_binary(env, (const unsigned char *)msg, strlen(msg)) : am_nil;
}

static ERL_NIF_TERM
make_stmt_error(ErlNifEnv *env, sqlite_nif_stmt *stmt, int rc)
{
    return enif_make_tuple3(env, am_error, enif_make_int(env, rc), make_errmsg(env, stmt->db->sqlite));
}

static ERL_NIF_TERM
finalize_stmt(ErlNifEnv *env, sqlite_nif_stmt *stmt)
{
    if (!stmt->sqlite)
        return am_ok;

    int rc = sqlite3_finalize(stmt->sqlite);
    stmt->sqlite = NULL;
    ERL_NIF_TERM result = (rc == SQLITE_OK || !env) ? am_ok : make_stmt_error(env, stmt, rc);
    enif_release_resource(stmt->db);
    stmt->db = NULL;
    return result;
}

static void
stmt_type_destructor(ErlNifEnv *env, void *arg)
{
    finalize_stmt(NULL, arg);
}

static int
on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info)
{
    am_ok = enif_make_atom(env, "ok");
    am_error = enif_make_atom(env, "error");
    am_nil = enif_make_atom(env, "nil");
    am_true = enif_make_atom(env, "true");
    am_false = enif_make_atom(env, "false");
    am_system_error = enif_make_atom(env, "system_error");
    am_badarg = enif_make_atom(env, "badarg");
    am_trailing_sql = enif_make_atom(env, "trailing_sql");
    am_autocommit = enif_make_atom(env, "autocommit");
    am_done = enif_make_atom(env, "done");
    am_rows = enif_make_atom(env, "rows");

    db_t = enif_open_resource_type(env, "sqlite_nif", "db", db_type_destructor, ERL_NIF_RT_CREATE, NULL);
    if (!db_t)
        return -1;

    stmt_t = enif_open_resource_type(env, "sqlite_nif", "stmt", stmt_type_destructor, ERL_NIF_RT_CREATE, NULL);
    if (!stmt_t)
        return -1;

    return 0;
}

static ERL_NIF_TERM
make_badarg(ErlNifEnv *env, ERL_NIF_TERM arg)
{
    ERL_NIF_TERM badarg = enif_make_tuple2(env, am_badarg, arg);
    return enif_raise_exception(env, badarg);
}

static int
get_live_db(ErlNifEnv *env, ERL_NIF_TERM term, sqlite_nif **db)
{
    return enif_get_resource(env, term, db_t, (void **)db) && (*db)->sqlite != NULL;
}

static int
get_live_stmt(ErlNifEnv *env, ERL_NIF_TERM term, sqlite_nif_stmt **stmt)
{
    return enif_get_resource(env, term, stmt_t, (void **)stmt) && (*stmt)->sqlite != NULL;
}

static const char *
inspect_c_str(ErlNifEnv *env, ERL_NIF_TERM term)
{
    ErlNifBinary str;
    if (!enif_inspect_iolist_as_binary(env, term, &str) || str.size == 0)
        return NULL;

    if (memchr(str.data, 0, str.size) != str.data + str.size - 1)
        return NULL;

    return (const char *)str.data;
}

static ERL_NIF_TERM
sqlite_nif_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    const char *path = inspect_c_str(env, argv[0]);
    if (!path)
        return enif_make_badarg(env);

    int flags;
    if (!enif_get_int(env, argv[1], &flags))
        return make_badarg(env, argv[1]);

    sqlite_nif *db = enif_alloc_resource(db_t, sizeof(sqlite_nif));
    if (!db)
        return enif_raise_exception(env, am_system_error);

    int rc = sqlite3_open_v2(path, &db->sqlite, flags, NULL);
    if (rc != SQLITE_OK)
    {
        enif_release_resource(db);
        return enif_make_int(env, rc);
    }

    ERL_NIF_TERM db_resource = enif_make_resource(env, db);
    enif_release_resource(db);
    return db_resource;
}

static int
reader_authorizer(void *ctx, int action, const char *name, const char *arg, const char *db, const char *source)
{
    if (action == SQLITE_ATTACH || action == SQLITE_DETACH)
        return SQLITE_DENY;

    if (action != SQLITE_PRAGMA)
        return SQLITE_OK;

    if (!arg)
    {
        if (sqlite3_stricmp(name, "optimize") == 0 || sqlite3_stricmp(name, "wal_checkpoint") == 0 ||
            sqlite3_stricmp(name, "incremental_vacuum") == 0 || sqlite3_stricmp(name, "shrink_memory") == 0)
            return SQLITE_DENY;

        return SQLITE_OK;
    }

    static const char *const metadata[] = {
        "table_info", "table_xinfo", "table_list", "index_info", "index_xinfo",
        "index_list", "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check"
    };
    for (size_t i = 0; i < sizeof(metadata) / sizeof(metadata[0]); i++)
        if (sqlite3_stricmp(name, metadata[i]) == 0)
            return SQLITE_OK;

    return SQLITE_DENY;
}

static ERL_NIF_TERM
sqlite_nif_restrict_reader(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    return enif_make_int(env, sqlite3_set_authorizer(db->sqlite, reader_authorizer, NULL));
}

static ERL_NIF_TERM
sqlite_nif_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!enif_get_resource(env, argv[0], db_t, (void **)&db))
        return make_badarg(env, argv[0]);

    if (db->sqlite != NULL)
    {
        int rc = sqlite3_close(db->sqlite);
        if (rc != SQLITE_OK)
            return enif_make_int(env, rc);

        db->sqlite = NULL;
    }

    return am_ok;
}

static ERL_NIF_TERM
sqlite_nif_prepare(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    ErlNifBinary sql;
    if (!enif_inspect_binary(env, argv[1], &sql))
        return make_badarg(env, argv[1]);

    if (sql.size && memchr(sql.data, 0, sql.size))
        return enif_make_badarg(env);

    int flags;
    if (!enif_get_int(env, argv[2], &flags))
        return make_badarg(env, argv[2]);

    sqlite_nif_stmt *stmt = enif_alloc_resource(stmt_t, sizeof(sqlite_nif_stmt));
    if (!stmt)
        return enif_raise_exception(env, am_system_error);

    *stmt = (sqlite_nif_stmt){0};
    const char *start = (const char *)sql.data;
    const char *tail;
    int rc = sqlite3_prepare_v3(db->sqlite, start, sql.size, flags, &stmt->sqlite, &tail);
    if (rc != SQLITE_OK)
    {
        enif_release_resource(stmt);
        return enif_make_int(env, rc);
    }

    if (!stmt->sqlite)
    {
        enif_release_resource(stmt);
        return enif_make_badarg(env);
    }

    enif_keep_resource(db);
    stmt->db = db;

    if (tail != start + sql.size)
    {
        finalize_stmt(NULL, stmt);
        enif_release_resource(stmt);
        return enif_make_tuple2(env, am_trailing_sql, enif_make_int64(env, tail - start));
    }

    ERL_NIF_TERM stmt_resource = enif_make_resource(env, stmt);
    enif_release_resource(stmt);
    return stmt_resource;
}

static ERL_NIF_TERM
sqlite_nif_bind_text(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    ErlNifBinary text;
    if (!enif_inspect_binary(env, argv[2], &text))
        return make_badarg(env, argv[2]);

    int rc = sqlite3_bind_text64(stmt->sqlite, idx, (char *)text.data, text.size, SQLITE_TRANSIENT, SQLITE_UTF8);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_bind_blob(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    ErlNifBinary blob;
    if (!enif_inspect_binary(env, argv[2], &blob))
        return make_badarg(env, argv[2]);

    int rc = sqlite3_bind_blob64(stmt->sqlite, idx, blob.data, blob.size, SQLITE_TRANSIENT);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_bind_integer(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    ErlNifSInt64 i;
    if (!enif_get_int64(env, argv[2], &i))
        return make_badarg(env, argv[2]);

    int rc = sqlite3_bind_int64(stmt->sqlite, idx, i);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_bind_float(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    double f;
    if (!enif_get_double(env, argv[2], &f))
        return make_badarg(env, argv[2]);

    int rc = sqlite3_bind_double(stmt->sqlite, idx, f);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_bind_null(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    int rc = sqlite3_bind_null(stmt->sqlite, idx);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
reset_stmt(ErlNifEnv *env, sqlite_nif_stmt *stmt, ERL_NIF_TERM success)
{
    int rc = sqlite3_reset(stmt->sqlite);
    return rc == SQLITE_OK ? success : make_stmt_error(env, stmt, rc);
}

static ERL_NIF_TERM
reset_after_error(ErlNifEnv *env, sqlite_nif_stmt *stmt, int rc)
{
    ERL_NIF_TERM error = make_stmt_error(env, stmt, rc);
    sqlite3_reset(stmt->sqlite);
    return error;
}

static ERL_NIF_TERM
sqlite_nif_reset(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    return reset_stmt(env, stmt, am_ok);
}

static ERL_NIF_TERM
make_cell(ErlNifEnv *env, sqlite3_stmt *stmt, int idx)
{
    switch (sqlite3_column_type(stmt, idx))
    {
    case SQLITE_INTEGER:
        return enif_make_int64(env, sqlite3_column_int64(stmt, idx));

    case SQLITE_FLOAT:
        return enif_make_double(env, sqlite3_column_double(stmt, idx));

    case SQLITE_TEXT:
        return make_binary(env, sqlite3_column_text(stmt, idx), sqlite3_column_bytes(stmt, idx));

    case SQLITE_BLOB:
        return make_binary(env, sqlite3_column_blob(stmt, idx), sqlite3_column_bytes(stmt, idx));

    default:
        return am_nil;
    }
}

static ERL_NIF_TERM
make_row(ErlNifEnv *env, sqlite3_stmt *stmt)
{
    unsigned int column_count = sqlite3_column_count(stmt);
    ERL_NIF_TERM columns[column_count];

    for (unsigned int i = 0; i < column_count; i++)
        columns[i] = make_cell(env, stmt, i);

    return enif_make_list_from_array(env, columns, column_count);
}

static ERL_NIF_TERM
sqlite_nif_step(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int rc = sqlite3_step(stmt->sqlite);

    if (rc == SQLITE_ROW)
        return make_row(env, stmt->sqlite);

    if (rc == SQLITE_DONE)
        return reset_stmt(env, stmt, am_done);

    return reset_after_error(env, stmt, rc);
}

static ERL_NIF_TERM
sqlite_nif_multi_step(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    unsigned int steps;
    if (!enif_get_uint(env, argv[1], &steps))
        return make_badarg(env, argv[1]);

    ERL_NIF_TERM rows = enif_make_list(env, 0);

    for (unsigned int step = 0; step < steps; step++)
    {
        if (!enif_is_current_process_alive(env))
            return reset_stmt(env, stmt, am_done);

        int rc = sqlite3_step(stmt->sqlite);
        switch (rc)
        {
        case SQLITE_DONE:
            return reset_stmt(env, stmt, enif_make_tuple2(env, am_done, rows));

        case SQLITE_ROW:
            rows = enif_make_list_cell(env, make_row(env, stmt->sqlite), rows);
            break;

        default:
            return reset_after_error(env, stmt, rc);
        }
    }

    return enif_make_tuple2(env, am_rows, rows);
}

static ERL_NIF_TERM
sqlite_nif_interrupt(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    sqlite3_interrupt(db->sqlite);
    return am_ok;
}

static ERL_NIF_TERM
sqlite_nif_finalize(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!enif_get_resource(env, argv[0], stmt_t, (void **)&stmt))
        return make_badarg(env, argv[0]);

    return finalize_stmt(env, stmt);
}

static ERL_NIF_TERM
bind_row(ErlNifEnv *env, sqlite_nif_stmt *stmt, const ErlNifBinary *types, ERL_NIF_TERM row)
{
    for (size_t i = 0; i < types->size; i++)
    {
        ERL_NIF_TERM value;
        if (!enif_get_list_cell(env, row, &value, &row))
            return enif_make_badarg(env);

        int index = (int)i + 1;
        int rc;
        int type = enif_is_identical(value, am_nil) ? SQLITE_NULL : types->data[i];
        switch (type)
        {
        case SQLITE_NULL:
            rc = sqlite3_bind_null(stmt->sqlite, index);
            break;

        case SQLITE_INTEGER:
        {
            ErlNifSInt64 integer;
            if (!enif_get_int64(env, value, &integer))
                return enif_make_badarg(env);

            rc = sqlite3_bind_int64(stmt->sqlite, index, integer);
            break;
        }

        case SQLITE_FLOAT:
        {
            double number;
            if (!enif_get_double(env, value, &number))
                return enif_make_badarg(env);

            rc = sqlite3_bind_double(stmt->sqlite, index, number);
            break;
        }

        case SQLITE_TEXT:
        case SQLITE_BLOB:
        {
            ErlNifBinary bin;
            if (!enif_inspect_binary(env, value, &bin))
                return enif_make_badarg(env);

            if (type == SQLITE_TEXT)
                rc = sqlite3_bind_text64(stmt->sqlite, index, (char *)bin.data, bin.size, SQLITE_TRANSIENT, SQLITE_UTF8);
            else
                rc = sqlite3_bind_blob64(stmt->sqlite, index, bin.data, bin.size, SQLITE_TRANSIENT);
            break;
        }

        default:
            return enif_make_badarg(env);
        }

        if (rc != SQLITE_OK)
            return make_stmt_error(env, stmt, rc);
    }

    return enif_is_empty_list(env, row) ? am_ok : enif_make_badarg(env);
}

static ERL_NIF_TERM
exec_rows(ErlNifEnv *env, sqlite_nif_stmt *stmt, const ErlNifBinary *types, ERL_NIF_TERM rows)
{
    ERL_NIF_TERM row;
    while (enif_get_list_cell(env, rows, &row, &rows))
    {
        if (!enif_is_current_process_alive(env))
            return reset_stmt(env, stmt, am_done);

        ERL_NIF_TERM bound = bind_row(env, stmt, types, row);
        if (!enif_is_identical(bound, am_ok))
        {
            sqlite3_reset(stmt->sqlite);
            return bound;
        }

        int rc = sqlite3_step(stmt->sqlite);
        if (rc != SQLITE_DONE)
            return reset_after_error(env, stmt, rc);

        rc = sqlite3_reset(stmt->sqlite);
        if (rc != SQLITE_OK)
            return make_stmt_error(env, stmt, rc);
    }

    return enif_is_empty_list(env, rows) ? am_done : enif_make_badarg(env);
}

static ERL_NIF_TERM
sqlite_nif_exec_each(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int stmt_param_count = sqlite3_bind_parameter_count(stmt->sqlite);
    ErlNifBinary types;
    if (!enif_inspect_binary(env, argv[1], &types) || types.size != (size_t)stmt_param_count)
        return enif_make_badarg(env);

    if (enif_is_empty_list(env, argv[2]))
        return am_done;

    if (sqlite3_get_autocommit(stmt->db->sqlite))
        return am_autocommit;

    // Copy any execution error before clearing the last or partially bound row.
    ERL_NIF_TERM result = exec_rows(env, stmt, &types, argv[2]);
    int rc = sqlite3_clear_bindings(stmt->sqlite);
    if (rc != SQLITE_OK && enif_is_identical(result, am_done))
        return make_stmt_error(env, stmt, rc);

    return result;
}

static ERL_NIF_TERM
sqlite_nif_fetch_all(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    ERL_NIF_TERM rows = enif_make_list(env, 0);

    while (1)
    {
        if (!enif_is_current_process_alive(env))
            return reset_stmt(env, stmt, am_done);

        int rc = sqlite3_step(stmt->sqlite);
        switch (rc)
        {
        case SQLITE_DONE:
            return reset_stmt(env, stmt, rows);

        case SQLITE_ROW:
            rows = enif_make_list_cell(env, make_row(env, stmt->sqlite), rows);
            break;

        default:
            return reset_after_error(env, stmt, rc);
        }
    }
}

static ERL_NIF_TERM
sqlite_nif_changes64(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    sqlite_int64 changes = sqlite3_changes64(db->sqlite);
    return enif_make_int64(env, changes);
}

static ERL_NIF_TERM
sqlite_nif_total_changes64(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    sqlite_int64 total_changes = sqlite3_total_changes64(db->sqlite);
    return enif_make_int64(env, total_changes);
}

static ERL_NIF_TERM
sqlite_nif_clear_bindings(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int rc = sqlite3_clear_bindings(stmt->sqlite);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_enable_load_extension(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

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
        return make_badarg(env, argv[1]);
    }

    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_sql(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    const char *sql = sqlite3_sql(stmt->sqlite);
    return make_binary(env, (unsigned char *)sql, strlen(sql));
}

static ERL_NIF_TERM
sqlite_nif_expanded_sql(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    char *sql = sqlite3_expanded_sql(stmt->sqlite);
    ERL_NIF_TERM bin = make_binary(env, (unsigned char *)sql, strlen(sql));
    sqlite3_free(sql);
    return bin;
}

static ERL_NIF_TERM
sqlite_nif_get_autocommit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    int autocommit = sqlite3_get_autocommit(db->sqlite);
    return enif_make_int(env, autocommit);
}

static ERL_NIF_TERM
sqlite_nif_last_insert_rowid(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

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
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int column_count = sqlite3_column_count(stmt->sqlite);
    return enif_make_int(env, column_count);
}

static ERL_NIF_TERM
sqlite_nif_column_name(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    const char *name = sqlite3_column_name(stmt->sqlite, idx);
    if (!name)
    {
        if (idx < 0 || idx >= sqlite3_column_count(stmt->sqlite))
            return make_badarg(env, argv[1]);

        return enif_raise_exception(env, am_system_error);
    }

    return make_binary(env, (unsigned char *)name, strlen(name));
}

static ERL_NIF_TERM
sqlite_nif_column_names(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int column_count = sqlite3_column_count(stmt->sqlite);
    if (column_count == 0)
        return enif_make_list(env, 0);

    ERL_NIF_TERM columns[column_count];

    for (int i = 0; i < column_count; i++)
    {
        const char *name = sqlite3_column_name(stmt->sqlite, i);
        if (!name)
            return enif_raise_exception(env, am_system_error);

        columns[i] = make_binary(env, (unsigned char *)name, strlen(name));
    }

    return enif_make_list_from_array(env, columns, column_count);
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_count(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int bind_parameter_count = sqlite3_bind_parameter_count(stmt->sqlite);
    return enif_make_int(env, bind_parameter_count);
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_index(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    const char *name = inspect_c_str(env, argv[1]);
    if (!name)
        return enif_make_badarg(env);

    int idx = sqlite3_bind_parameter_index(stmt->sqlite, name);
    return enif_make_int(env, idx);
}

static ERL_NIF_TERM
sqlite_nif_bind_parameter_name(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif_stmt *stmt;
    if (!get_live_stmt(env, argv[0], &stmt))
        return make_badarg(env, argv[0]);

    int idx;
    if (!enif_get_int(env, argv[1], &idx))
        return make_badarg(env, argv[1]);

    const char *name = sqlite3_bind_parameter_name(stmt->sqlite, idx);
    if (!name)
        return am_nil;

    return make_binary(env, (unsigned char *)name, strlen(name));
}

static ERL_NIF_TERM
sqlite_nif_exec(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    if (!get_live_db(env, argv[0], &db))
        return make_badarg(env, argv[0]);

    const char *sql = inspect_c_str(env, argv[1]);
    if (!sql)
        return enif_make_badarg(env);

    int rc = sqlite3_exec(db->sqlite, sql, NULL, NULL, NULL);
    return enif_make_int(env, rc);
}

static ERL_NIF_TERM
sqlite_nif_errstr(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    int rc;
    if (!enif_get_int(env, argv[0], &rc))
        return enif_make_badarg(env);

    const char *errstr = sqlite3_errstr(rc);
    return make_binary(env, (unsigned char *)errstr, strlen(errstr));
}

static ERL_NIF_TERM
sqlite_nif_errmsg(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    sqlite_nif *db;
    sqlite_nif_stmt *stmt;

    if (get_live_db(env, argv[0], &db))
        return make_errmsg(env, db->sqlite);
    if (get_live_stmt(env, argv[0], &stmt))
        return make_errmsg(env, stmt->db->sqlite);

    return make_badarg(env, argv[0]);
}

static ErlNifFunc nif_funcs[] = {
    {"dirty_io_open_nif", 2, sqlite_nif_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dirty_io_close_nif", 1, sqlite_nif_close, ERL_NIF_DIRTY_JOB_IO_BOUND},

    {"restrict_reader_nif", 1, sqlite_nif_restrict_reader, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"prepare_nif", 3, sqlite_nif_prepare, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"finalize_nif", 1, sqlite_nif_finalize, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"reset_nif", 1, sqlite_nif_reset, ERL_NIF_DIRTY_JOB_CPU_BOUND},

    {"bind_parameter_count", 1, sqlite_nif_bind_parameter_count, 0},
    {"bind_parameter_index_nif", 2, sqlite_nif_bind_parameter_index, 0},
    {"bind_parameter_name", 2, sqlite_nif_bind_parameter_name, 0},
    {"bind_text_nif", 3, sqlite_nif_bind_text, 0},
    {"dirty_cpu_bind_text_nif", 3, sqlite_nif_bind_text, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"bind_blob_nif", 3, sqlite_nif_bind_blob, 0},
    {"dirty_cpu_bind_blob_nif", 3, sqlite_nif_bind_blob, ERL_NIF_DIRTY_JOB_CPU_BOUND},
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
    {"dirty_io_exec_each_nif", 3, sqlite_nif_exec_each, ERL_NIF_DIRTY_JOB_IO_BOUND},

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
    {"errstr", 1, sqlite_nif_errstr, 0},
    {"errmsg", 1, sqlite_nif_errmsg, 0},
};

ERL_NIF_INIT(Elixir.SQLiteNIF, nif_funcs, on_load, NULL, NULL, NULL)
