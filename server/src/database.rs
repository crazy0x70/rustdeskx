use hbb_common::{
    anyhow::{anyhow, Context},
    bytes::Bytes,
    log,
    tokio::sync::oneshot,
    ResultType,
};
use libsqlite3_sys as ffi;
use once_cell::sync::Lazy;
use sqlx::{
    sqlite::{SqliteConnectOptions, SqliteJournalMode, SqliteSynchronous},
    ConnectOptions, Connection, Error as SqlxError, SqliteConnection,
};
#[cfg(test)]
use sqlx::Row;
use std::{
    collections::HashSet,
    ffi::{CStr, CString},
    ops::DerefMut,
    os::raw::{c_char, c_int, c_void},
    path::Path,
    ptr,
    str::FromStr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Condvar, Mutex as StdMutex, RwLock as StdRwLock,
    },
    thread::JoinHandle,
    time::{Duration, Instant},
};

const DEFAULT_MAX_DATABASE_CONNECTIONS: usize = 4;
const DEFAULT_SQLITE_BUSY_TIMEOUT_MS: u64 = 5_000;
const MAX_BATCH_SIZE: usize = 512;
const MAX_COALESCE_WAIT_US: u64 = 250;
const IDLE_COALESCE_US: u64 = 25;

static GUID_PREFIX: Lazy<[u8; 8]> = Lazy::new(|| {
    let raw = *uuid::Uuid::new_v4().as_bytes();
    let mut prefix = [0u8; 8];
    prefix.copy_from_slice(&raw[..8]);
    prefix
});
static GUID_SEQ: AtomicU64 = AtomicU64::new(1);

/// Generates a globally unique, strictly monotonic 16-byte GUID with zero hot-path syscalls.
#[inline]
pub fn next_monotonic_guid() -> [u8; 16] {
    let mut out = [0u8; 16];
    out[..8].copy_from_slice(&*GUID_PREFIX);
    let seq = GUID_SEQ.fetch_add(1, Ordering::Relaxed);
    out[8..].copy_from_slice(&seq.to_be_bytes());
    out
}

type Pool = deadpool::managed::Pool<DbPool>;

pub struct DbPool {
    url: String,
    busy_timeout_ms: u64,
}

fn is_memory_url(url: &str) -> bool {
    url == ":memory:" || url.contains(":memory:") || url.contains("mode=memory")
}

fn strip_sqlite_scheme(url: &str) -> &str {
    let trimmed = url.trim();
    trimmed
        .strip_prefix("sqlite://")
        .or_else(|| trimmed.strip_prefix("sqlite:"))
        .or_else(|| trimmed.strip_prefix("file:"))
        .unwrap_or(trimmed)
}

fn ensure_parent_dir(url: &str) -> ResultType<()> {
    if is_memory_url(url) {
        return Ok(());
    }
    let without_scheme = strip_sqlite_scheme(url);
    let path_only = without_scheme.split('?').next().unwrap_or(without_scheme);
    if path_only.is_empty() || path_only == ":memory:" {
        return Ok(());
    }
    let path = Path::new(path_only);
    if path.is_dir() {
        return Err(anyhow!(
            "Database path {} is a directory, expected a SQLite file",
            path.display()
        ));
    }
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() && !parent.exists() {
            std::fs::create_dir_all(parent).with_context(|| {
                format!(
                    "Failed to create parent directory for database {}",
                    path.display()
                )
            })?;
        }
    }
    Ok(())
}

fn build_connect_options(url: &str, busy_timeout_ms: u64) -> Result<SqliteConnectOptions, SqlxError> {
    let mut opt = SqliteConnectOptions::from_str(url)?
        .create_if_missing(true)
        .journal_mode(SqliteJournalMode::Wal)
        .synchronous(SqliteSynchronous::Normal)
        .busy_timeout(Duration::from_millis(busy_timeout_ms))
        .pragma("temp_store", "MEMORY")
        .pragma("cache_size", "-65536")
        .pragma("mmap_size", "268435456")
        .pragma("wal_autocheckpoint", "4096");
    opt.disable_statement_logging();
    Ok(opt)
}

#[async_trait::async_trait]
impl deadpool::managed::Manager for DbPool {
    type Type = SqliteConnection;
    type Error = SqlxError;

    async fn create(&self) -> Result<SqliteConnection, SqlxError> {
        let opt = build_connect_options(&self.url, self.busy_timeout_ms)?;
        SqliteConnection::connect_with(&opt).await
    }

    async fn recycle(
        &self,
        _obj: &mut SqliteConnection,
    ) -> deadpool::managed::RecycleResult<SqlxError> {
        Ok(())
    }
}

struct UpsertRow {
    guid: [u8; 16],
    id: Arc<str>,
    uuid: Bytes,
    pk: Bytes,
    info: String,
    tx: oneshot::Sender<Result<(), String>>,
}

enum WriteOp {
    Upsert(UpsertRow),
    UpdateByGuid {
        guid: Vec<u8>,
        id: String,
        pk: Bytes,
        info: String,
        tx: oneshot::Sender<Result<(), String>>,
    },
    GetPeer {
        id: String,
        tx: oneshot::Sender<Result<Option<Peer>, String>>,
    },
    #[cfg(test)]
    PragmaString {
        sql: &'static str,
        tx: oneshot::Sender<Result<String, String>>,
    },
    #[cfg(test)]
    PragmaI64 {
        sql: &'static str,
        tx: oneshot::Sender<Result<i64, String>>,
    },
}

struct WriterQueue {
    ops: Vec<WriteOp>,
    closed: bool,
}

struct RawSqliteWriter {
    db: *mut ffi::sqlite3,
    stmt_begin: *mut ffi::sqlite3_stmt,
    stmt_commit: *mut ffi::sqlite3_stmt,
    stmt_rollback: *mut ffi::sqlite3_stmt,
    stmt_upsert_512: *mut ffi::sqlite3_stmt,
    stmt_upsert_128: *mut ffi::sqlite3_stmt,
    stmt_upsert_32: *mut ffi::sqlite3_stmt,
    stmt_upsert_8: *mut ffi::sqlite3_stmt,
    stmt_upsert_1: *mut ffi::sqlite3_stmt,
    stmt_update_id_guid: *mut ffi::sqlite3_stmt,
    stmt_update_guid_any: *mut ffi::sqlite3_stmt,
    stmt_get_peer: *mut ffi::sqlite3_stmt,
}

// Exclusively owned by a single thread at a time (`SQLITE_OPEN_NOMUTEX`).
unsafe impl Send for RawSqliteWriter {}

impl Drop for RawSqliteWriter {
    fn drop(&mut self) {
        unsafe {
            for stmt in [
                self.stmt_begin,
                self.stmt_commit,
                self.stmt_rollback,
                self.stmt_upsert_512,
                self.stmt_upsert_128,
                self.stmt_upsert_32,
                self.stmt_upsert_8,
                self.stmt_upsert_1,
                self.stmt_update_id_guid,
                self.stmt_update_guid_any,
                self.stmt_get_peer,
            ] {
                if !stmt.is_null() {
                    ffi::sqlite3_finalize(stmt);
                }
            }
            if !self.db.is_null() {
                ffi::sqlite3_close_v2(self.db);
            }
        }
    }
}

fn sqlite_errmsg(db: *mut ffi::sqlite3) -> String {
    unsafe {
        let msg = ffi::sqlite3_errmsg(db);
        if msg.is_null() {
            "unknown sqlite error".to_owned()
        } else {
            CStr::from_ptr(msg).to_string_lossy().into_owned()
        }
    }
}

fn exec_sql(db: *mut ffi::sqlite3, sql: &str) -> ResultType<()> {
    let c_sql = CString::new(sql)?;
    let mut err_ptr: *mut c_char = ptr::null_mut();
    let rc = unsafe { ffi::sqlite3_exec(db, c_sql.as_ptr(), None, ptr::null_mut(), &mut err_ptr) };
    if rc != ffi::SQLITE_OK {
        let msg = if !err_ptr.is_null() {
            let s = unsafe { CStr::from_ptr(err_ptr).to_string_lossy().into_owned() };
            unsafe { ffi::sqlite3_free(err_ptr as *mut c_void) };
            s
        } else {
            sqlite_errmsg(db)
        };
        return Err(anyhow!("sqlite3_exec failed ({rc}): {msg}"));
    }
    Ok(())
}

fn prepare_stmt(db: *mut ffi::sqlite3, sql: &str) -> ResultType<*mut ffi::sqlite3_stmt> {
    let mut stmt: *mut ffi::sqlite3_stmt = ptr::null_mut();
    let rc = unsafe {
        ffi::sqlite3_prepare_v2(
            db,
            sql.as_ptr() as *const c_char,
            sql.len() as c_int,
            &mut stmt,
            ptr::null_mut(),
        )
    };
    if rc != ffi::SQLITE_OK || stmt.is_null() {
        return Err(anyhow!(
            "sqlite3_prepare_v2 failed ({rc}): {}",
            sqlite_errmsg(db)
        ));
    }
    Ok(stmt)
}

fn build_multirow_upsert_sql(rows: usize) -> String {
    let mut sql = String::with_capacity(110 + rows * 12);
    sql.push_str("INSERT INTO peer(guid, id, uuid, pk, info) VALUES ");
    for i in 0..rows {
        if i > 0 {
            sql.push(',');
        }
        sql.push_str("(?,?,?,?,?)");
    }
    sql.push_str(" ON CONFLICT(id) DO UPDATE SET pk=excluded.pk, info=excluded.info");
    sql
}

#[inline]
unsafe fn bind_blob_static(stmt: *mut ffi::sqlite3_stmt, idx: c_int, data: &[u8]) -> c_int {
    let ptr = if data.is_empty() {
        b"".as_ptr() as *const c_void
    } else {
        data.as_ptr() as *const c_void
    };
    ffi::sqlite3_bind_blob(stmt, idx, ptr, data.len() as c_int, None)
}

#[inline]
unsafe fn bind_text_static(stmt: *mut ffi::sqlite3_stmt, idx: c_int, data: &str) -> c_int {
    let ptr = if data.is_empty() {
        b"".as_ptr() as *const c_char
    } else {
        data.as_ptr() as *const c_char
    };
    ffi::sqlite3_bind_text(stmt, idx, ptr, data.len() as c_int, None)
}

#[inline]
unsafe fn step_and_reset(db: *mut ffi::sqlite3, stmt: *mut ffi::sqlite3_stmt) -> Result<(), String> {
    let rc = ffi::sqlite3_step(stmt);
    let _ = ffi::sqlite3_reset(stmt);
    if rc != ffi::SQLITE_DONE {
        return Err(format!("sqlite3_step failed ({rc}): {}", sqlite_errmsg(db)));
    }
    Ok(())
}

impl RawSqliteWriter {
    fn open(url: &str, busy_timeout_ms: u64) -> ResultType<(Self, Vec<Arc<str>>)> {
        let memory = is_memory_url(url);
        let (target, use_uri) = if memory {
            (":memory:".to_owned(), false)
        } else if url.trim().starts_with("file:") {
            (url.trim().to_owned(), true)
        } else {
            let stripped = strip_sqlite_scheme(url);
            let path_only = stripped.split('?').next().unwrap_or(stripped);
            (path_only.to_owned(), false)
        };
        let c_target = CString::new(target.as_str())?;
        let mut flags =
            ffi::SQLITE_OPEN_READWRITE | ffi::SQLITE_OPEN_CREATE | ffi::SQLITE_OPEN_NOMUTEX;
        if use_uri {
            flags |= ffi::SQLITE_OPEN_URI;
        }
        let mut db: *mut ffi::sqlite3 = ptr::null_mut();
        let rc = unsafe { ffi::sqlite3_open_v2(c_target.as_ptr(), &mut db, flags, ptr::null()) };
        if rc != ffi::SQLITE_OK || db.is_null() {
            let msg = if db.is_null() {
                format!("sqlite3_open_v2 failed ({rc})")
            } else {
                let m = sqlite_errmsg(db);
                unsafe { ffi::sqlite3_close_v2(db) };
                format!("sqlite3_open_v2 failed ({rc}): {m}")
            };
            return Err(anyhow!(msg));
        }

        let init_result = (|| -> ResultType<(Self, Vec<Arc<str>>)> {
            unsafe {
                ffi::sqlite3_busy_timeout(db, busy_timeout_ms.min(i32::MAX as u64) as c_int);
            }
            if !memory {
                exec_sql(db, "PRAGMA page_size = 8192;")?;
            }
            exec_sql(
                db,
                "PRAGMA journal_mode = WAL;
                 PRAGMA synchronous = NORMAL;
                 PRAGMA temp_store = MEMORY;
                 PRAGMA cache_size = -65536;
                 PRAGMA mmap_size = 268435456;
                 PRAGMA wal_autocheckpoint = 4096;",
            )?;
            exec_sql(
                db,
                "create table if not exists peer (
                    id varchar(100) primary key not null,
                    guid blob not null,
                    uuid blob not null,
                    pk blob not null,
                    created_at datetime not null default('2026-01-01 00:00:00'),
                    user blob,
                    status tinyint,
                    note varchar(300),
                    info text not null
                ) without rowid;
                drop index if exists index_peer_user;
                drop index if exists index_peer_created_at;
                drop index if exists index_peer_status;",
            )?;

            let id_is_pk = {
                let stmt = prepare_stmt(db, "PRAGMA table_info('peer')")?;
                let mut found_pk = false;
                unsafe {
                    while ffi::sqlite3_step(stmt) == ffi::SQLITE_ROW {
                        let name_ptr = ffi::sqlite3_column_text(stmt, 1);
                        let pk_ord = ffi::sqlite3_column_int64(stmt, 5);
                        if !name_ptr.is_null() {
                            let name = CStr::from_ptr(name_ptr as *const c_char).to_string_lossy();
                            if name == "id" && pk_ord > 0 {
                                found_pk = true;
                            }
                        }
                    }
                    ffi::sqlite3_finalize(stmt);
                }
                found_pk
            };
            if id_is_pk {
                exec_sql(db, "drop index if exists index_peer_id;")?;
            } else {
                exec_sql(
                    db,
                    "create unique index if not exists index_peer_id on peer (id);",
                )?;
            }

            if !memory {
                exec_sql(
                    db,
                    "BEGIN IMMEDIATE;
                     INSERT OR REPLACE INTO peer(id, guid, uuid, pk, info)
                         VALUES ('__wal_prealloc__', zeroblob(131072), X'', X'', '{}');
                     DELETE FROM peer WHERE id = '__wal_prealloc__';
                     COMMIT;",
                )?;
            }

            let mut existing_ids = Vec::new();
            {
                let stmt = prepare_stmt(db, "SELECT id FROM peer")?;
                unsafe {
                    while ffi::sqlite3_step(stmt) == ffi::SQLITE_ROW {
                        let ptr = ffi::sqlite3_column_text(stmt, 0);
                        let len = ffi::sqlite3_column_bytes(stmt, 0) as usize;
                        if !ptr.is_null() {
                            let slice = std::slice::from_raw_parts(ptr, len);
                            if let Ok(s) = std::str::from_utf8(slice) {
                                existing_ids.push(Arc::from(s));
                            }
                        }
                    }
                    ffi::sqlite3_finalize(stmt);
                }
            }

            let writer = RawSqliteWriter {
                db,
                stmt_begin: prepare_stmt(db, "BEGIN IMMEDIATE")?,
                stmt_commit: prepare_stmt(db, "COMMIT")?,
                stmt_rollback: prepare_stmt(db, "ROLLBACK")?,
                stmt_upsert_512: prepare_stmt(db, &build_multirow_upsert_sql(512))?,
                stmt_upsert_128: prepare_stmt(db, &build_multirow_upsert_sql(128))?,
                stmt_upsert_32: prepare_stmt(db, &build_multirow_upsert_sql(32))?,
                stmt_upsert_8: prepare_stmt(db, &build_multirow_upsert_sql(8))?,
                stmt_upsert_1: prepare_stmt(db, &build_multirow_upsert_sql(1))?,
                stmt_update_id_guid: prepare_stmt(
                    db,
                    "UPDATE peer SET pk=?, info=? WHERE id=? AND guid=?",
                )?,
                stmt_update_guid_any: prepare_stmt(
                    db,
                    "UPDATE peer SET id=?, pk=?, info=? WHERE guid=?",
                )?,
                stmt_get_peer: prepare_stmt(
                    db,
                    "SELECT guid, id, uuid, pk, user, status, info FROM peer WHERE id = ?",
                )?,
            };
            Ok((writer, existing_ids))
        })();

        match init_result {
            Ok(v) => Ok(v),
            Err(e) => {
                unsafe { ffi::sqlite3_close_v2(db) };
                Err(e)
            }
        }
    }

    #[inline]
    fn execute_upsert_stmt(
        &mut self,
        stmt: *mut ffi::sqlite3_stmt,
        rows: &[UpsertRow],
    ) -> Result<(), String> {
        unsafe {
            let mut param = 1 as c_int;
            for row in rows {
                bind_blob_static(stmt, param, &row.guid);
                bind_text_static(stmt, param + 1, &row.id);
                bind_blob_static(stmt, param + 2, &row.uuid);
                bind_blob_static(stmt, param + 3, &row.pk);
                bind_text_static(stmt, param + 4, &row.info);
                param += 5;
            }
            let res = step_and_reset(self.db, stmt);
            ffi::sqlite3_clear_bindings(stmt);
            res
        }
    }

    fn execute_upserts_in_tx(&mut self, rows: &[UpsertRow]) -> Result<(), String> {
        let mut idx = 0usize;
        while rows.len() - idx >= 512 {
            self.execute_upsert_stmt(self.stmt_upsert_512, &rows[idx..idx + 512])?;
            idx += 512;
        }
        while rows.len() - idx >= 128 {
            self.execute_upsert_stmt(self.stmt_upsert_128, &rows[idx..idx + 128])?;
            idx += 128;
        }
        while rows.len() - idx >= 32 {
            self.execute_upsert_stmt(self.stmt_upsert_32, &rows[idx..idx + 32])?;
            idx += 32;
        }
        while rows.len() - idx >= 8 {
            self.execute_upsert_stmt(self.stmt_upsert_8, &rows[idx..idx + 8])?;
            idx += 8;
        }
        while idx < rows.len() {
            self.execute_upsert_stmt(self.stmt_upsert_1, &rows[idx..idx + 1])?;
            idx += 1;
        }
        Ok(())
    }

    /// Executes an upsert slice as a single atomic transaction. When the slice length matches a
    /// pre-compiled multi-row statement (`512`, `128`, `32`, `8`, `1`), SQLite's implicit statement
    /// transaction runs in ONE `sqlite3_step` call with no extra `BEGIN`/`COMMIT` round-trips.
    fn execute_upserts_atomic(&mut self, rows: &[UpsertRow]) -> Result<(), String> {
        match rows.len() {
            0 => Ok(()),
            512 => self.execute_upsert_stmt(self.stmt_upsert_512, rows),
            128 => self.execute_upsert_stmt(self.stmt_upsert_128, rows),
            32 => self.execute_upsert_stmt(self.stmt_upsert_32, rows),
            8 => self.execute_upsert_stmt(self.stmt_upsert_8, rows),
            1 => self.execute_upsert_stmt(self.stmt_upsert_1, rows),
            _ => {
                unsafe { step_and_reset(self.db, self.stmt_begin)? };
                if let Err(e) = self.execute_upserts_in_tx(rows) {
                    let _ = unsafe { step_and_reset(self.db, self.stmt_rollback) };
                    return Err(e);
                }
                if let Err(e) = unsafe { step_and_reset(self.db, self.stmt_commit) } {
                    let _ = unsafe { step_and_reset(self.db, self.stmt_rollback) };
                    return Err(e);
                }
                Ok(())
            }
        }
    }

    fn update_by_guid(
        &mut self,
        guid: &[u8],
        id: &str,
        pk: &[u8],
        info: &str,
    ) -> Result<(), String> {
        unsafe {
            bind_blob_static(self.stmt_update_id_guid, 1, pk);
            bind_text_static(self.stmt_update_id_guid, 2, info);
            bind_text_static(self.stmt_update_id_guid, 3, id);
            bind_blob_static(self.stmt_update_id_guid, 4, guid);
            let res = step_and_reset(self.db, self.stmt_update_id_guid);
            ffi::sqlite3_clear_bindings(self.stmt_update_id_guid);
            res?;
            if ffi::sqlite3_changes(self.db) > 0 {
                return Ok(());
            }
            bind_text_static(self.stmt_update_guid_any, 1, id);
            bind_blob_static(self.stmt_update_guid_any, 2, pk);
            bind_text_static(self.stmt_update_guid_any, 3, info);
            bind_blob_static(self.stmt_update_guid_any, 4, guid);
            let res2 = step_and_reset(self.db, self.stmt_update_guid_any);
            ffi::sqlite3_clear_bindings(self.stmt_update_guid_any);
            res2
        }
    }

    fn get_peer(&mut self, id: &str) -> Result<Option<Peer>, String> {
        unsafe {
            bind_text_static(self.stmt_get_peer, 1, id);
            let rc = ffi::sqlite3_step(self.stmt_get_peer);
            let res = if rc == ffi::SQLITE_ROW {
                let col_blob = |col: c_int| -> Vec<u8> {
                    let p = ffi::sqlite3_column_blob(self.stmt_get_peer, col) as *const u8;
                    let n = ffi::sqlite3_column_bytes(self.stmt_get_peer, col) as usize;
                    if p.is_null() || n == 0 {
                        Vec::new()
                    } else {
                        std::slice::from_raw_parts(p, n).to_vec()
                    }
                };
                let col_text = |col: c_int| -> String {
                    let p = ffi::sqlite3_column_text(self.stmt_get_peer, col);
                    let n = ffi::sqlite3_column_bytes(self.stmt_get_peer, col) as usize;
                    if p.is_null() || n == 0 {
                        String::new()
                    } else {
                        String::from_utf8_lossy(std::slice::from_raw_parts(p, n)).into_owned()
                    }
                };
                let user = if ffi::sqlite3_column_type(self.stmt_get_peer, 4) == ffi::SQLITE_NULL {
                    None
                } else {
                    Some(col_blob(4))
                };
                let status =
                    if ffi::sqlite3_column_type(self.stmt_get_peer, 5) == ffi::SQLITE_NULL {
                        None
                    } else {
                        Some(ffi::sqlite3_column_int64(self.stmt_get_peer, 5))
                    };
                Ok(Some(Peer {
                    guid: col_blob(0),
                    id: col_text(1),
                    uuid: col_blob(2),
                    pk: col_blob(3),
                    user,
                    status,
                    info: col_text(6),
                }))
            } else if rc == ffi::SQLITE_DONE {
                Ok(None)
            } else {
                Err(format!(
                    "get_peer sqlite3_step failed ({rc}): {}",
                    sqlite_errmsg(self.db)
                ))
            };
            ffi::sqlite3_reset(self.stmt_get_peer);
            ffi::sqlite3_clear_bindings(self.stmt_get_peer);
            res
        }
    }

    #[cfg(test)]
    fn pragma_string(&mut self, sql: &str) -> Result<String, String> {
        let stmt = prepare_stmt(self.db, sql).map_err(|e| e.to_string())?;
        unsafe {
            let rc = ffi::sqlite3_step(stmt);
            let out = if rc == ffi::SQLITE_ROW {
                let p = ffi::sqlite3_column_text(stmt, 0);
                let n = ffi::sqlite3_column_bytes(stmt, 0) as usize;
                if p.is_null() {
                    Ok(String::new())
                } else {
                    Ok(String::from_utf8_lossy(std::slice::from_raw_parts(p, n)).into_owned())
                }
            } else {
                Err(sqlite_errmsg(self.db))
            };
            ffi::sqlite3_finalize(stmt);
            out
        }
    }

    #[cfg(test)]
    fn pragma_i64(&mut self, sql: &str) -> Result<i64, String> {
        let stmt = prepare_stmt(self.db, sql).map_err(|e| e.to_string())?;
        unsafe {
            let rc = ffi::sqlite3_step(stmt);
            let out = if rc == ffi::SQLITE_ROW {
                Ok(ffi::sqlite3_column_int64(stmt, 0))
            } else {
                Err(sqlite_errmsg(self.db))
            };
            ffi::sqlite3_finalize(stmt);
            out
        }
    }
}

fn run_writer_thread(
    mut writer: RawSqliteWriter,
    queue: Arc<(StdMutex<WriterQueue>, Condvar)>,
    push_seq: Arc<AtomicU64>,
    known_ids: Arc<StdRwLock<HashSet<Arc<str>>>>,
) {
    let mut batch: Vec<WriteOp> = Vec::with_capacity(MAX_BATCH_SIZE);
    let mut upsert_buf: Vec<UpsertRow> = Vec::with_capacity(MAX_BATCH_SIZE);
    let mut ids_to_record: Vec<Arc<str>> = Vec::with_capacity(MAX_BATCH_SIZE);
    let (lock, cvar) = &*queue;

    loop {
        {
            let mut q = lock.lock().unwrap();
            while q.ops.is_empty() && !q.closed {
                q = cvar.wait(q).unwrap();
            }
            if q.ops.is_empty() && q.closed {
                break;
            }
            // Adaptive push-activity coalescing: break immediately at MAX_BATCH_SIZE,
            // after 25 us with no new pushes, or at 250 us hard ceiling.
            if !q.closed && q.ops.len() < MAX_BATCH_SIZE {
                let start_wait = Instant::now();
                let mut last_seq = push_seq.load(Ordering::Acquire);
                let mut last_change = start_wait;
                drop(q);
                loop {
                    let now = Instant::now();
                    if now.duration_since(start_wait) >= Duration::from_micros(MAX_COALESCE_WAIT_US)
                    {
                        break;
                    }
                    let cur_seq = push_seq.load(Ordering::Acquire);
                    if cur_seq != last_seq {
                        last_seq = cur_seq;
                        last_change = now;
                        if lock.lock().unwrap().ops.len() >= MAX_BATCH_SIZE {
                            break;
                        }
                    } else if now.duration_since(last_change)
                        >= Duration::from_micros(IDLE_COALESCE_US)
                    {
                        break;
                    }
                    std::hint::spin_loop();
                }
                q = lock.lock().unwrap();
            }
            batch.clear();
            std::mem::swap(&mut batch, &mut q.ops);
        }

        let all_upserts = batch.iter().all(|op| matches!(op, WriteOp::Upsert(_)));
        if all_upserts {
            upsert_buf.clear();
            for op in batch.drain(..) {
                if let WriteOp::Upsert(row) = op {
                    upsert_buf.push(row);
                }
            }
            let res = writer.execute_upserts_atomic(&upsert_buf);
            ids_to_record.clear();
            match res {
                Ok(()) => {
                    // Wake all waiting Tokio tasks IMMEDIATELY after durable commit,
                    // then record known_ids in parallel on this OS thread.
                    for row in upsert_buf.drain(..) {
                        let _ = row.tx.send(Ok(()));
                        ids_to_record.push(row.id);
                    }
                    if let Ok(mut guard) = known_ids.write() {
                        for id in ids_to_record.drain(..) {
                            guard.insert(id);
                        }
                    }
                }
                Err(msg) => {
                    for row in upsert_buf.drain(..) {
                        let _ = row.tx.send(Err(msg.clone()));
                    }
                }
            }
            continue;
        }

        let has_writes = batch
            .iter()
            .any(|op| matches!(op, WriteOp::Upsert(_) | WriteOp::UpdateByGuid { .. }));
        let mut in_tx = false;
        if has_writes && unsafe { step_and_reset(writer.db, writer.stmt_begin) }.is_ok() {
            in_tx = true;
        }

        upsert_buf.clear();
        let mut completed_upserts: Vec<(Arc<str>, oneshot::Sender<Result<(), String>>)> =
            Vec::new();
        let mut completed_updates: Vec<(oneshot::Sender<Result<(), String>>, Result<(), String>)> =
            Vec::new();
        let mut tx_err: Option<String> = None;

        let flush_pending = |writer: &mut RawSqliteWriter,
                             pending: &mut Vec<UpsertRow>,
                             completed: &mut Vec<(Arc<str>, oneshot::Sender<Result<(), String>>)>,
                             tx_err: &mut Option<String>| {
            if pending.is_empty() {
                return;
            }
            if tx_err.is_none() {
                if let Err(e) = writer.execute_upserts_in_tx(pending) {
                    *tx_err = Some(e);
                }
            }
            for row in pending.drain(..) {
                completed.push((row.id, row.tx));
            }
        };

        for op in batch.drain(..) {
            match op {
                WriteOp::Upsert(row) => upsert_buf.push(row),
                WriteOp::UpdateByGuid {
                    guid,
                    id,
                    pk,
                    info,
                    tx,
                } => {
                    flush_pending(&mut writer, &mut upsert_buf, &mut completed_upserts, &mut tx_err);
                    let res = if let Some(ref e) = tx_err {
                        Err(e.clone())
                    } else {
                        writer.update_by_guid(&guid, &id, &pk, &info)
                    };
                    completed_updates.push((tx, res));
                }
                WriteOp::GetPeer { id, tx } => {
                    flush_pending(&mut writer, &mut upsert_buf, &mut completed_upserts, &mut tx_err);
                    let _ = tx.send(writer.get_peer(&id));
                }
                #[cfg(test)]
                WriteOp::PragmaString { sql, tx } => {
                    let _ = tx.send(writer.pragma_string(sql));
                }
                #[cfg(test)]
                WriteOp::PragmaI64 { sql, tx } => {
                    let _ = tx.send(writer.pragma_i64(sql));
                }
            }
        }
        flush_pending(&mut writer, &mut upsert_buf, &mut completed_upserts, &mut tx_err);

        if in_tx {
            if tx_err.is_some() {
                let _ = unsafe { step_and_reset(writer.db, writer.stmt_rollback) };
            } else if let Err(e) = unsafe { step_and_reset(writer.db, writer.stmt_commit) } {
                let _ = unsafe { step_and_reset(writer.db, writer.stmt_rollback) };
                tx_err = Some(e);
            }
        }

        ids_to_record.clear();
        for (id, tx) in completed_upserts {
            match &tx_err {
                Some(e) => {
                    let _ = tx.send(Err(e.clone()));
                }
                None => {
                    let _ = tx.send(Ok(()));
                    ids_to_record.push(id);
                }
            }
        }
        for (tx, res) in completed_updates {
            match (&tx_err, res) {
                (Some(ce), _) => {
                    let _ = tx.send(Err(ce.clone()));
                }
                (None, r) => {
                    let _ = tx.send(r);
                }
            }
        }
        if tx_err.is_none() && !ids_to_record.is_empty() {
            if let Ok(mut guard) = known_ids.write() {
                for id in ids_to_record.drain(..) {
                    guard.insert(id);
                }
            }
        }
    }
}

struct WriterHandle {
    queue: Arc<(StdMutex<WriterQueue>, Condvar)>,
    push_seq: Arc<AtomicU64>,
    thread: StdMutex<Option<JoinHandle<()>>>,
}

impl Drop for WriterHandle {
    fn drop(&mut self) {
        {
            let mut q = self.queue.0.lock().unwrap();
            q.closed = true;
            self.queue.1.notify_one();
        }
        if let Some(handle) = self.thread.lock().unwrap().take() {
            let _ = handle.join();
        }
    }
}

#[derive(Clone)]
pub struct Database {
    pool: Option<Pool>,
    writer: Arc<WriterHandle>,
    known_ids: Arc<StdRwLock<HashSet<Arc<str>>>>,
}

#[derive(Default, sqlx::FromRow)]
pub struct Peer {
    pub guid: Vec<u8>,
    #[allow(dead_code)]
    pub id: String,
    pub uuid: Vec<u8>,
    pub pk: Vec<u8>,
    #[allow(dead_code)]
    pub user: Option<Vec<u8>>,
    pub info: String,
    #[allow(dead_code)]
    pub status: Option<i64>,
}

impl Database {
    pub async fn new(url: &str) -> ResultType<Database> {
        let n: usize = std::env::var("MAX_DATABASE_CONNECTIONS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(DEFAULT_MAX_DATABASE_CONNECTIONS);
        let busy_timeout_ms: u64 = std::env::var("SQLITE_BUSY_TIMEOUT_MS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(DEFAULT_SQLITE_BUSY_TIMEOUT_MS);
        Self::new_with_options(url, n, busy_timeout_ms).await
    }

    pub async fn new_with_options(
        url: &str,
        max_connections: usize,
        busy_timeout_ms: u64,
    ) -> ResultType<Database> {
        ensure_parent_dir(url)?;
        let memory = is_memory_url(url);
        let n = if memory { 1 } else { max_connections.max(1) };
        let busy_timeout_ms = busy_timeout_ms.max(100);
        log::debug!(
            "MAX_DATABASE_CONNECTIONS={}, SQLITE_BUSY_TIMEOUT_MS={}",
            n,
            busy_timeout_ms
        );

        Lazy::force(&GUID_PREFIX);

        let (raw_writer, existing_ids) = RawSqliteWriter::open(url, busy_timeout_ms)?;
        let known_ids = Arc::new(StdRwLock::new(existing_ids.into_iter().collect()));

        let pool = if memory {
            None
        } else {
            let p = Pool::new(
                DbPool {
                    url: url.to_owned(),
                    busy_timeout_ms,
                },
                n,
            );
            let _ = p.get().await?;
            Some(p)
        };

        let queue = Arc::new((
            StdMutex::new(WriterQueue {
                ops: Vec::with_capacity(MAX_BATCH_SIZE),
                closed: false,
            }),
            Condvar::new(),
        ));
        let push_seq = Arc::new(AtomicU64::new(0));
        let queue_for_thread = queue.clone();
        let push_seq_for_thread = push_seq.clone();
        let known_for_thread = known_ids.clone();
        let thread = std::thread::Builder::new()
            .name("hbbs-db-writer".to_owned())
            .spawn(move || {
                run_writer_thread(
                    raw_writer,
                    queue_for_thread,
                    push_seq_for_thread,
                    known_for_thread,
                );
            })?;

        Ok(Database {
            pool,
            writer: Arc::new(WriterHandle {
                queue,
                push_seq,
                thread: StdMutex::new(Some(thread)),
            }),
            known_ids,
        })
    }

    #[inline]
    fn enqueue(&self, op: WriteOp) -> ResultType<()> {
        let (lock, cvar) = &*self.writer.queue;
        let mut q = lock.lock().unwrap();
        if q.closed {
            return Err(anyhow!("db writer closed"));
        }
        let was_empty = q.ops.is_empty();
        q.ops.push(op);
        self.writer.push_seq.fetch_add(1, Ordering::Release);
        if was_empty {
            cvar.notify_one();
        }
        Ok(())
    }

    pub fn snapshot_peer_ids(&self) -> Vec<Arc<str>> {
        self.known_ids
            .read()
            .map(|set| set.iter().cloned().collect())
            .unwrap_or_default()
    }

    #[cfg(test)]
    pub async fn journal_mode(&self) -> ResultType<String> {
        if let Some(pool) = &self.pool {
            let row = sqlx::query("PRAGMA journal_mode;")
                .fetch_one(pool.get().await?.deref_mut())
                .await?;
            Ok(row.try_get::<String, _>(0)?)
        } else {
            let (tx, rx) = oneshot::channel();
            self.enqueue(WriteOp::PragmaString {
                sql: "PRAGMA journal_mode;",
                tx,
            })?;
            rx.await?.map_err(|e| anyhow!(e))
        }
    }

    #[cfg(test)]
    pub async fn busy_timeout_ms(&self) -> ResultType<i64> {
        if let Some(pool) = &self.pool {
            let row = sqlx::query("PRAGMA busy_timeout;")
                .fetch_one(pool.get().await?.deref_mut())
                .await?;
            Ok(row.try_get::<i64, _>(0)?)
        } else {
            let (tx, rx) = oneshot::channel();
            self.enqueue(WriteOp::PragmaI64 {
                sql: "PRAGMA busy_timeout;",
                tx,
            })?;
            rx.await?.map_err(|e| anyhow!(e))
        }
    }

    pub async fn get_peer(&self, id: &str) -> ResultType<Option<Peer>> {
        if let Some(pool) = &self.pool {
            Ok(sqlx::query_as::<_, Peer>(
                "SELECT guid, id, uuid, pk, user, status, info FROM peer WHERE id = ?",
            )
            .bind(id)
            .fetch_optional(pool.get().await?.deref_mut())
            .await?)
        } else {
            let (tx, rx) = oneshot::channel();
            self.enqueue(WriteOp::GetPeer {
                id: id.to_owned(),
                tx,
            })?;
            rx.await?.map_err(|e| anyhow!(e))
        }
    }

    #[inline]
    pub async fn upsert_peer_fast(
        &self,
        guid: [u8; 16],
        id: Arc<str>,
        uuid: Bytes,
        pk: Bytes,
        info: String,
    ) -> ResultType<()> {
        let (tx, rx) = oneshot::channel();
        self.enqueue(WriteOp::Upsert(UpsertRow {
            guid,
            id,
            uuid,
            pk,
            info,
            tx,
        }))?;
        rx.await?.map_err(|e| anyhow!(e))
    }

    pub async fn insert_peer(
        &self,
        id: &str,
        uuid: &[u8],
        pk: &[u8],
        info: &str,
    ) -> ResultType<Vec<u8>> {
        let guid = next_monotonic_guid();
        self.upsert_peer_fast(
            guid,
            Arc::from(id),
            Bytes::copy_from_slice(uuid),
            Bytes::copy_from_slice(pk),
            info.to_owned(),
        )
        .await?;
        Ok(guid.to_vec())
    }

    pub async fn update_pk(
        &self,
        guid: &[u8],
        id: &str,
        pk: &[u8],
        info: &str,
    ) -> ResultType<()> {
        let (tx, rx) = oneshot::channel();
        self.enqueue(WriteOp::UpdateByGuid {
            guid: guid.to_vec(),
            id: id.to_owned(),
            pk: Bytes::copy_from_slice(pk),
            info: info.to_owned(),
            tx,
        })?;
        rx.await?.map_err(|e| anyhow!(e))
    }
}

#[cfg(test)]
mod tests {
    use hbb_common::tokio;

    struct TempDbFile(std::path::PathBuf);
    impl Drop for TempDbFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
            let mut wal = self.0.as_os_str().to_os_string();
            wal.push("-wal");
            let _ = std::fs::remove_file(wal);
            let mut shm = self.0.as_os_str().to_os_string();
            shm.push("-shm");
            let _ = std::fs::remove_file(shm);
        }
    }

    struct TempDirGuard(std::path::PathBuf);
    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn test_insert() {
        insert();
    }

    #[tokio::main(flavor = "multi_thread")]
    async fn insert() {
        let db_path = std::env::temp_dir().join(format!(
            "rustdeskx-server-test-{}.sqlite3",
            uuid::Uuid::new_v4()
        ));
        let _guard = TempDbFile(db_path.clone());
        let db = super::Database::new(db_path.to_str().unwrap())
            .await
            .unwrap();
        let mut jobs = vec![];
        for i in 0..100 {
            let cloned = db.clone();
            let id = i.to_string();
            let a = tokio::spawn(async move {
                let guid = cloned
                    .insert_peer(&id, b"uuid", b"pk1", r#"{"ip":"127.0.0.1"}"#)
                    .await
                    .unwrap();
                cloned
                    .update_pk(&guid, &id, b"pk2", r#"{"ip":"127.0.0.2"}"#)
                    .await
                    .unwrap();
            });
            jobs.push(a);
        }
        hbb_common::futures::future::join_all(jobs).await;

        let mut read_jobs = vec![];
        for i in 0..100 {
            let cloned = db.clone();
            let id = i.to_string();
            let a = tokio::spawn(async move {
                let peer = cloned.get_peer(&id).await.unwrap().expect("peer exists");
                assert_eq!(peer.id, id);
                assert_eq!(peer.pk, b"pk2");
                assert_eq!(peer.info, r#"{"ip":"127.0.0.2"}"#);
            });
            read_jobs.push(a);
        }
        hbb_common::futures::future::join_all(read_jobs).await;
    }

    #[tokio::test]
    async fn test_wal_mode_busy_timeout_and_parent_dir() {
        let base_dir = std::env::temp_dir().join(format!(
            "rustdeskx-db-wal-test-{}",
            uuid::Uuid::new_v4()
        ));
        let _dir_guard = TempDirGuard(base_dir.clone());
        let db_path = base_dir.join("nested").join("db_v2.sqlite3");
        let db = super::Database::new_with_options(db_path.to_str().unwrap(), 4, 5_000)
            .await
            .unwrap();

        assert_eq!(db.journal_mode().await.unwrap().to_lowercase(), "wal");
        assert_eq!(db.busy_timeout_ms().await.unwrap(), 5_000);
        assert!(db_path.exists());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn test_concurrent_multi_connection_writes_no_sqlite_busy() {
        let db_path = std::env::temp_dir().join(format!(
            "rustdeskx-db-concurrency-{}.sqlite3",
            uuid::Uuid::new_v4()
        ));
        let _guard = TempDbFile(db_path.clone());
        let db = super::Database::new_with_options(db_path.to_str().unwrap(), 8, 5_000)
            .await
            .unwrap();

        let mut writers = Vec::new();
        for i in 0..64 {
            let cloned = db.clone();
            writers.push(tokio::spawn(async move {
                let id = format!("peer-{i}");
                let guid = cloned
                    .insert_peer(&id, b"uuid-1", b"pk-0", r#"{"ip":"10.0.0.1"}"#)
                    .await?;
                for rev in 1..=3 {
                    let pk = format!("pk-{rev}");
                    let info = format!(r#"{{"ip":"10.0.0.{rev}"}}"#);
                    cloned.update_pk(&guid, &id, pk.as_bytes(), &info).await?;
                }
                hbb_common::ResultType::<()>::Ok(())
            }));
        }

        let mut readers = Vec::new();
        for i in 0..64 {
            let cloned = db.clone();
            readers.push(tokio::spawn(async move {
                let id = format!("peer-{i}");
                for _ in 0..5 {
                    let _ = cloned.get_peer(&id).await?;
                }
                hbb_common::ResultType::<()>::Ok(())
            }));
        }

        for res in hbb_common::futures::future::join_all(writers).await {
            res.unwrap().unwrap();
        }
        for res in hbb_common::futures::future::join_all(readers).await {
            res.unwrap().unwrap();
        }

        for i in 0..64 {
            let peer = db
                .get_peer(&format!("peer-{i}"))
                .await
                .unwrap()
                .expect("peer persisted");
            assert_eq!(peer.pk, b"pk-3");
            assert_eq!(peer.info, r#"{"ip":"10.0.0.3"}"#);
        }
    }

    #[tokio::test]
    async fn test_invalid_url_returns_error_not_panic() {
        let dir = std::env::temp_dir().join(format!(
            "rustdeskx-db-dir-err-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let _dir_guard = TempDirGuard(dir.clone());
        let res = super::Database::new_with_options(dir.to_str().unwrap(), 1, 500).await;
        assert!(res.is_err());
    }
}
