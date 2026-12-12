use crate::common::*;
use crate::database;
use hbb_common::{bytes::Bytes, log, rendezvous_proto::*, ResultType};
use once_cell::sync::Lazy;
use serde_derive::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    net::{IpAddr, SocketAddr},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex as StdMutex, RwLock as StdRwLock,
    },
    time::{Duration, Instant},
};

pub const NUM_SHARDS: usize = 64;
const EPOCH_OFFSET_MS: u64 = 1_000_000_000;

static MONO_EPOCH: Lazy<Instant> = Lazy::new(Instant::now);

#[inline]
pub(crate) fn now_ms() -> u64 {
    EPOCH_OFFSET_MS.saturating_add(MONO_EPOCH.elapsed().as_millis() as u64)
}

#[inline]
fn shard_index_bytes(bytes: &[u8]) -> usize {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    ((hash ^ (hash >> 32)) as usize) & (NUM_SHARDS - 1)
}

#[inline]
fn shard_index_ip(ip: IpAddr) -> usize {
    match ip {
        IpAddr::V4(v4) => shard_index_bytes(&v4.octets()),
        IpAddr::V6(v6) => shard_index_bytes(&v6.octets()),
    }
}

pub(crate) type IpBlockEntry = ((u32, Instant), (HashSet<String>, Instant));
pub(crate) type IpChangeEntry = (Instant, HashMap<String, i32>);

pub(crate) struct ShardedIpBlocker {
    shards: [StdMutex<HashMap<IpAddr, IpBlockEntry>>; NUM_SHARDS],
}

impl ShardedIpBlocker {
    fn new() -> Self {
        Self {
            shards: std::array::from_fn(|_| StdMutex::new(HashMap::new())),
        }
    }

    #[inline]
    pub(crate) fn check_and_record(&self, ip: IpAddr, id: &str) -> bool {
        let mut lock = self.shards[shard_index_ip(ip)].lock().unwrap();
        let now = Instant::now();
        if let Some(old) = lock.get_mut(&ip) {
            let counter = &mut old.0;
            if counter.1.elapsed().as_secs() > IP_BLOCK_DUR {
                counter.0 = 0;
            } else if counter.0 > 30 {
                return false;
            }
            counter.0 += 1;
            counter.1 = now;

            let counter = &mut old.1;
            let is_new = !counter.0.contains(id);
            if counter.1.elapsed().as_secs() > DAY_SECONDS {
                counter.0.clear();
            } else if counter.0.len() > 300 {
                return !is_new;
            }
            if is_new {
                counter.0.insert(id.to_owned());
            }
            counter.1 = now;
        } else {
            lock.insert(ip, ((0, now), (Default::default(), now)));
        }
        true
    }

    pub(crate) fn retain_fresh(&self) {
        for shard in &self.shards {
            let mut lock = shard.lock().unwrap();
            lock.retain(|_, (a, b)| {
                a.1.elapsed().as_secs() <= IP_BLOCK_DUR || b.1.elapsed().as_secs() <= DAY_SECONDS
            });
        }
    }

    pub(crate) fn total_len(&self) -> usize {
        self.shards.iter().map(|s| s.lock().unwrap().len()).sum()
    }

    pub(crate) fn get_snapshot(&self, ip: IpAddr) -> Option<(u32, u64, usize, u64)> {
        let lock = self.shards[shard_index_ip(ip)].lock().unwrap();
        lock.get(&ip).map(|(a, b)| {
            (
                a.0,
                a.1.elapsed().as_secs(),
                b.0.len(),
                b.1.elapsed().as_secs(),
            )
        })
    }

    pub(crate) fn remove(&self, ip: IpAddr) {
        self.shards[shard_index_ip(ip)].lock().unwrap().remove(&ip);
    }

    pub(crate) fn page(&self, start: usize, count: usize) -> Vec<(IpAddr, u32, u64, usize, u64)> {
        let mut out = Vec::new();
        let mut seen = 0usize;
        for shard in &self.shards {
            let lock = shard.lock().unwrap();
            for (ip, (a, b)) in lock.iter() {
                if seen >= start && out.len() < count {
                    out.push((
                        *ip,
                        a.0,
                        a.1.elapsed().as_secs(),
                        b.0.len(),
                        b.1.elapsed().as_secs(),
                    ));
                }
                seen += 1;
                if out.len() >= count {
                    return out;
                }
            }
        }
        out
    }
}

pub(crate) struct ShardedIpChanges {
    shards: [StdMutex<HashMap<String, IpChangeEntry>>; NUM_SHARDS],
}

impl ShardedIpChanges {
    fn new() -> Self {
        Self {
            shards: std::array::from_fn(|_| StdMutex::new(HashMap::new())),
        }
    }

    pub(crate) fn record(&self, id: &str, ip: &str) {
        let mut lock = self.shards[shard_index_bytes(id.as_bytes())].lock().unwrap();
        if let Some((tm, ips)) = lock.get_mut(id) {
            if tm.elapsed().as_secs() > IP_CHANGE_DUR {
                *tm = Instant::now();
                ips.clear();
                ips.insert(ip.to_owned(), 1);
            } else if let Some(v) = ips.get_mut(ip) {
                *v += 1;
            } else {
                ips.insert(ip.to_owned(), 1);
            }
        } else {
            lock.insert(
                id.to_owned(),
                (Instant::now(), HashMap::from([(ip.to_owned(), 1)])),
            );
        }
    }

    pub(crate) fn retain_fresh(&self) {
        for shard in &self.shards {
            let mut lock = shard.lock().unwrap();
            lock.retain(|_, v| v.0.elapsed().as_secs() < IP_CHANGE_DUR_X2 && v.1.len() > 1);
        }
    }

    pub(crate) fn total_len(&self) -> usize {
        self.shards.iter().map(|s| s.lock().unwrap().len()).sum()
    }

    pub(crate) fn get_snapshot(&self, id: &str) -> Option<(u64, HashMap<String, i32>)> {
        let lock = self.shards[shard_index_bytes(id.as_bytes())].lock().unwrap();
        lock.get(id).map(|(tm, ips)| (tm.elapsed().as_secs(), ips.clone()))
    }

    pub(crate) fn remove(&self, id: &str) {
        self.shards[shard_index_bytes(id.as_bytes())]
            .lock()
            .unwrap()
            .remove(id);
    }

    pub(crate) fn page(&self, start: usize, count: usize) -> Vec<(String, u64, HashMap<String, i32>)> {
        let mut out = Vec::new();
        let mut seen = 0usize;
        for shard in &self.shards {
            let lock = shard.lock().unwrap();
            for (id, (tm, ips)) in lock.iter() {
                if seen >= start && out.len() < count {
                    out.push((id.clone(), tm.elapsed().as_secs(), ips.clone()));
                }
                seen += 1;
                if out.len() >= count {
                    return out;
                }
            }
        }
        out
    }
}

pub(crate) static IP_BLOCKER: Lazy<ShardedIpBlocker> = Lazy::new(ShardedIpBlocker::new);
pub(crate) static IP_CHANGES: Lazy<ShardedIpChanges> = Lazy::new(ShardedIpChanges::new);

pub const IP_CHANGE_DUR: u64 = 180;
pub const IP_CHANGE_DUR_X2: u64 = IP_CHANGE_DUR * 2;
pub const DAY_SECONDS: u64 = 3600 * 24;
pub const IP_BLOCK_DUR: u64 = 60;

#[derive(Debug, Default, Serialize, Deserialize, Clone)]
pub(crate) struct PeerInfo {
    #[serde(default)]
    pub(crate) ip: String,
}

#[inline]
fn serialize_peer_info(ip: &str) -> String {
    if !ip.bytes().any(|b| b == b'"' || b == b'\\' || b < 0x20) {
        let mut s = String::with_capacity(ip.len() + 9);
        s.push_str(r#"{"ip":""#);
        s.push_str(ip);
        s.push_str(r#""}"#);
        s
    } else {
        serde_json::to_string(&PeerInfo { ip: ip.to_owned() }).unwrap_or_default()
    }
}

pub struct Peer {
    pub(crate) socket_addr: SocketAddr,
    pub(crate) guid: [u8; 16],
    pub(crate) has_guid: bool,
    pub(crate) uuid: Bytes,
    pub(crate) pk: Bytes,
    pub(crate) info: PeerInfo,
    pub(crate) reg_pk: (u32, Instant),
}

impl Default for Peer {
    fn default() -> Self {
        Self {
            socket_addr: "0.0.0.0:0".parse().unwrap(),
            guid: [0u8; 16],
            has_guid: false,
            uuid: Bytes::new(),
            pk: Bytes::new(),
            info: Default::default(),
            reg_pk: (0, get_expired_time()),
        }
    }
}

pub struct PeerEntry {
    pub(crate) id_arc: Arc<str>,
    pub(crate) last_reg_ms: AtomicU64,
    pub(crate) inner: StdRwLock<Peer>,
}

impl PeerEntry {
    fn new_empty(id_arc: Arc<str>) -> Self {
        Self {
            id_arc,
            last_reg_ms: AtomicU64::new(0),
            inner: StdRwLock::new(Peer {
                guid: database::next_monotonic_guid(),
                has_guid: true,
                ..Default::default()
            }),
        }
    }

    fn from_db_peer(id_arc: Arc<str>, v: database::Peer) -> Self {
        let mut guid = [0u8; 16];
        let has_guid = if v.guid.len() == 16 {
            guid.copy_from_slice(&v.guid);
            true
        } else {
            guid = database::next_monotonic_guid();
            !v.guid.is_empty()
        };
        Self {
            id_arc,
            last_reg_ms: AtomicU64::new(0),
            inner: StdRwLock::new(Peer {
                guid,
                has_guid,
                uuid: v.uuid.into(),
                pk: v.pk.into(),
                info: serde_json::from_str::<PeerInfo>(&v.info).unwrap_or_default(),
                ..Default::default()
            }),
        }
    }

    #[inline]
    pub(crate) fn touch_now(&self) {
        self.last_reg_ms.store(now_ms(), Ordering::Relaxed);
    }

    #[inline]
    pub(crate) fn elapsed_since_reg_ms(&self) -> u64 {
        let last = self.last_reg_ms.load(Ordering::Relaxed);
        if last == 0 {
            return u64::MAX;
        }
        now_ms().saturating_sub(last)
    }

    #[cfg(test)]
    pub(crate) fn mark_expired(&self) {
        self.last_reg_ms.store(0, Ordering::Relaxed);
    }

    #[inline]
    pub(crate) fn read(&self) -> std::sync::RwLockReadGuard<'_, Peer> {
        self.inner.read().unwrap()
    }

    #[inline]
    pub(crate) fn write(&self) -> std::sync::RwLockWriteGuard<'_, Peer> {
        self.inner.write().unwrap()
    }
}

pub type LockPeer = Arc<PeerEntry>;

struct PeerShard {
    entries: HashMap<Arc<str>, LockPeer>,
    /// Exact directory of peer IDs persisted in SQLite for this shard.
    /// Invariant: every row in SQLite `peer` table belongs to its shard's `persisted_ids`,
    /// and `prune_stale` NEVER removes from `persisted_ids`.
    persisted_ids: HashSet<Arc<str>>,
}

impl Default for PeerShard {
    fn default() -> Self {
        Self {
            entries: HashMap::new(),
            persisted_ids: HashSet::new(),
        }
    }
}

#[derive(Clone)]
pub struct PeerMap {
    shards: Arc<[StdRwLock<PeerShard>; NUM_SHARDS]>,
    pub(crate) db: database::Database,
}

impl PeerMap {
    pub(crate) async fn new() -> ResultType<Self> {
        let db = std::env::var("DB_URL").unwrap_or({
            let mut db = "db_v2.sqlite3".to_owned();
            #[cfg(all(windows, not(debug_assertions)))]
            {
                if let Some(path) = hbb_common::config::Config::icon_path().parent() {
                    db = format!("{}\\{}", path.to_str().unwrap_or("."), db);
                }
            }
            #[cfg(not(windows))]
            {
                db = format!("./{db}");
            }
            db
        });
        log::info!("DB_URL={}", db);
        let pm = Self::from_db(database::Database::new(&db).await?);
        Ok(pm)
    }

    pub fn from_db(db: database::Database) -> Self {
        let mut shards: [StdRwLock<PeerShard>; NUM_SHARDS] =
            std::array::from_fn(|_| StdRwLock::new(PeerShard::default()));
        for id in db.snapshot_peer_ids() {
            let idx = shard_index_bytes(id.as_bytes());
            shards[idx].get_mut().unwrap().persisted_ids.insert(id);
        }
        Self {
            shards: Arc::new(shards),
            db,
        }
    }

    #[inline]
    fn shard(&self, id: &str) -> &StdRwLock<PeerShard> {
        &self.shards[shard_index_bytes(id.as_bytes())]
    }

    #[inline]
    pub async fn update_pk(
        &mut self,
        id: String,
        peer: LockPeer,
        addr: SocketAddr,
        uuid: Bytes,
        pk: Bytes,
        ip: String,
    ) -> register_pk_response::Result {
        log::debug!("update_pk {} {:?} {:?} {:?}", id, addr, uuid, pk);
        let info_str = serialize_peer_info(&ip);
        let guid = {
            let mut w = peer.write();
            w.socket_addr = addr;
            w.uuid = uuid.clone();
            w.pk = pk.clone();
            w.info.ip = ip;
            if !w.has_guid {
                w.guid = database::next_monotonic_guid();
                w.has_guid = true;
            }
            w.guid
        };
        peer.touch_now();
        let id_arc = if peer.id_arc.as_ref() == id.as_str() {
            peer.id_arc.clone()
        } else {
            Arc::from(id.as_str())
        };

        // Pre-mark persisted_ids before awaiting commit (rolled back on Err) to avoid
        // post-commit lock thundering herd across waking worker tasks.
        let shard = self.shard(&id);
        let inserted_new = {
            if shard.read().unwrap().persisted_ids.contains(id.as_str()) {
                false
            } else {
                shard.write().unwrap().persisted_ids.insert(id_arc.clone())
            }
        };

        match self
            .db
            .upsert_peer_fast(guid, id_arc.clone(), uuid, pk, info_str)
            .await
        {
            Err(err) => {
                if inserted_new {
                    shard.write().unwrap().persisted_ids.remove(id_arc.as_ref());
                }
                log::error!("db.upsert_peer failed: {}", err);
                register_pk_response::Result::SERVER_ERROR
            }
            Ok(()) => register_pk_response::Result::OK,
        }
    }

    #[inline]
    pub async fn get(&self, id: &str) -> Option<LockPeer> {
        let shard = self.shard(id);
        {
            let r = shard.read().unwrap();
            if let Some(p) = r.entries.get(id) {
                return Some(p.clone());
            }
            if !r.persisted_ids.contains(id) {
                return None;
            }
        }
        if let Ok(Some(v)) = self.db.get_peer(id).await {
            let id_arc: Arc<str> = Arc::from(id);
            let loaded = Arc::new(PeerEntry::from_db_peer(id_arc.clone(), v));
            // Double-checked insert prevents split-brain Arcs under concurrent get() (S-CE1).
            let mut w = shard.write().unwrap();
            let entry = w.entries.entry(id_arc).or_insert_with(|| loaded).clone();
            debug_assert!(
                w.entries
                    .get(id)
                    .is_some_and(|stored| Arc::ptr_eq(stored, &entry)),
                "PeerMap shard must hold the single canonical Arc for peer id"
            );
            return Some(entry);
        }
        None
    }

    #[inline]
    pub async fn get_or(&self, id: &str) -> LockPeer {
        let shard = self.shard(id);
        let needs_db_load = {
            let r = shard.read().unwrap();
            if let Some(p) = r.entries.get(id) {
                return p.clone();
            }
            r.persisted_ids.contains(id)
        };
        if needs_db_load {
            if let Some(p) = self.get(id).await {
                return p;
            }
        }
        let mut w = shard.write().unwrap();
        if let Some(p) = w.entries.get(id) {
            return p.clone();
        }
        let id_arc: Arc<str> = Arc::from(id);
        let tmp = Arc::new(PeerEntry::new_empty(id_arc.clone()));
        w.entries.insert(id_arc, tmp.clone());
        tmp
    }

    #[inline]
    pub fn get_in_memory_sync(&self, id: &str) -> Option<LockPeer> {
        self.shard(id).read().unwrap().entries.get(id).cloned()
    }

    #[inline]
    pub async fn get_in_memory(&self, id: &str) -> Option<LockPeer> {
        self.get_in_memory_sync(id)
    }

    #[cfg(test)]
    #[inline]
    pub(crate) async fn is_in_memory(&self, id: &str) -> bool {
        self.shard(id).read().unwrap().entries.contains_key(id)
    }

    pub(crate) async fn stats(&self, reg_timeout_ms: i64) -> (usize, usize) {
        let timeout = reg_timeout_ms.max(0) as u64;
        let mut total = 0usize;
        let mut online = 0usize;
        for shard in self.shards.iter() {
            let r = shard.read().unwrap();
            total += r.entries.len();
            for peer in r.entries.values() {
                if peer.elapsed_since_reg_ms() < timeout {
                    online += 1;
                }
            }
        }
        (total, online)
    }

    pub(crate) async fn prune_stale(&self, max_idle: Duration) -> usize {
        let max_idle_ms = max_idle.as_millis() as u64;
        let mut removed = 0usize;
        for shard in self.shards.iter() {
            let mut w = shard.write().unwrap();
            let before = w.entries.len();
            w.entries.retain(|_, peer| {
                let reg_stale = peer.elapsed_since_reg_ms() >= max_idle_ms;
                if !reg_stale {
                    return true;
                }
                match peer.inner.try_read() {
                    Ok(r) => r.reg_pk.1.elapsed() < max_idle,
                    Err(_) => true,
                }
            });
            removed += before - w.entries.len();
        }
        removed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::tokio;
    use std::collections::HashMap;

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn behavioral_peer_map_reference_model_and_single_arc_identity() {
        let db = database::Database::new_with_options(":memory:", 1, 1_000)
            .await
            .unwrap();
        let mut pm = PeerMap::from_db(db);
        let mut model: HashMap<String, (Bytes, Bytes)> = HashMap::new();

        // Execute deterministic pseudo-random command trace across 24 peer IDs.
        let mut state: u64 = 0x5244_585F_1234_5678;
        let next_u64 = |s: &mut u64| {
            *s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            *s
        };

        for step in 0..160u32 {
            let op = next_u64(&mut state) % 5;
            let idx = (next_u64(&mut state) % 24) as u32;
            let id = format!("peer-{idx}");
            match op {
                0 | 1 => {
                    let peer = pm.get_or(&id).await;
                    let uuid = Bytes::from(format!("uuid-{idx}-{step}"));
                    let pk = Bytes::from(format!("pk-{idx}-{step}"));
                    let addr: SocketAddr = format!("127.0.0.1:{}", 20000 + (step % 1000))
                        .parse()
                        .unwrap();
                    let res = pm
                        .update_pk(id.clone(), peer, addr, uuid.clone(), pk.clone(), "127.0.0.1".into())
                        .await;
                    assert_eq!(res, register_pk_response::Result::OK);
                    model.insert(id, (uuid, pk));
                }
                2 => {
                    // Mark a random peer stale and prune; verify persisted_ids still reloads it from SQLite (S-CE2).
                    if let Some(p) = pm.get_in_memory(&id).await {
                        p.mark_expired();
                        p.write().reg_pk.1 = get_expired_time();
                        let removed = pm.prune_stale(Duration::from_secs(60)).await;
                        assert!(removed >= 1);
                        assert!(!pm.is_in_memory(&id).await);
                    }
                    // Concurrent get() race on evicted peer must return a SINGLE canonical Arc (S-CE1).
                    let expected = model.get(&id).cloned();
                    let mut handles = Vec::new();
                    for _ in 0..8 {
                        let pm_c = pm.clone();
                        let id_c = id.clone();
                        handles.push(tokio::spawn(async move { pm_c.get(&id_c).await }));
                    }
                    let mut got = Vec::new();
                    for h in handles {
                        got.push(h.await.unwrap());
                    }
                    match expected {
                        Some((_, exp_pk)) => {
                            let first = got[0].as_ref().expect("persisted peer must reload after prune");
                            assert_eq!(first.read().pk, exp_pk);
                            for other in &got[1..] {
                                let o = other.as_ref().expect("concurrent get must succeed");
                                assert!(
                                    Arc::ptr_eq(first, o),
                                    "S-CE1 invariant violated: split-brain Arcs for {id}"
                                );
                            }
                        }
                        None => {
                            assert!(got.iter().all(Option::is_none));
                        }
                    }
                }
                3 => {
                    // Unknown ID must miss cleanly without hitting SQLite.
                    let unknown = format!("unknown-{step}");
                    assert!(pm.get(&unknown).await.is_none());
                }
                _ => {
                    let (cached, online) = pm.stats(30_000).await;
                    assert!(online <= cached);
                }
            }
        }
    }
}
