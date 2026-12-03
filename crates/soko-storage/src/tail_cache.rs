use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

use bytes::Bytes;
use moka::{policy::EvictionPolicy, sync::Cache};

use crate::{config::TailCacheStats, lease::FileKey};

pub const MAX_TAIL_FILL_BYTES: u64 = 16 * 1024 * 1024;

const VICTIM_PRUNE_STEP: usize = 4;
const VICTIM_RETAIN_FLOOR: usize = 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct TailCacheKey {
    pub file_key: FileKey,
    pub phys_offset: u64,
    pub len: u64,
}

#[derive(Debug)]
pub struct TailCacheReservation {
    accounted_bytes: Arc<AtomicU64>,
    reserved: u64,
}

impl TailCacheReservation {
    #[must_use]
    pub(crate) fn from_parts(accounted_bytes: Arc<AtomicU64>, reserved: u64) -> Self {
        Self {
            accounted_bytes,
            reserved,
        }
    }

    #[must_use]
    pub fn new_tracked(accounted_bytes: Arc<AtomicU64>, reserved: u64) -> Self {
        accounted_bytes.fetch_add(reserved, Ordering::AcqRel);
        Self::from_parts(accounted_bytes, reserved)
    }
}

impl Drop for TailCacheReservation {
    fn drop(&mut self) {
        self.accounted_bytes
            .fetch_sub(self.reserved, Ordering::AcqRel);
    }
}

#[derive(Debug)]
pub struct ReservedSlice {
    data: Vec<u8>,
    _reservation: TailCacheReservation,
}

impl ReservedSlice {
    #[must_use]
    pub fn from_parts(data: Vec<u8>, reservation: TailCacheReservation) -> Self {
        Self {
            data,
            _reservation: reservation,
        }
    }

    #[must_use]
    pub fn as_slice(&self) -> &[u8] {
        &self.data
    }

    pub fn as_mut_slice(&mut self) -> &mut [u8] {
        &mut self.data
    }

    #[must_use]
    pub fn len(&self) -> usize {
        self.data.len()
    }

    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.data.is_empty()
    }
}

impl AsRef<[u8]> for ReservedSlice {
    fn as_ref(&self) -> &[u8] {
        self.as_slice()
    }
}

#[derive(Debug)]
struct EnabledTailCache {
    max_bytes: u64,
    effective_max_slice: u64,
    cache: Cache<TailCacheKey, Bytes>,
    accounted_bytes: Arc<AtomicU64>,
    victims: Mutex<VecDeque<TailCacheKey>>,
    hits: AtomicU64,
    misses: AtomicU64,
    bypasses: AtomicU64,
}

impl EnabledTailCache {
    fn new(max_bytes: u64, max_slice: u64, inline_read_threshold: u64) -> Self {
        let effective_max_slice = max_slice
            .min(max_bytes)
            .min(inline_read_threshold)
            .min(MAX_TAIL_FILL_BYTES);
        let cache = Cache::builder()
            .eviction_policy(EvictionPolicy::lru())
            .max_capacity(max_bytes)
            .weigher(|_key: &TailCacheKey, value: &Bytes| {
                u32::try_from(value.len()).unwrap_or(u32::MAX)
            })
            .build();
        Self {
            max_bytes,
            effective_max_slice,
            cache,
            accounted_bytes: Arc::new(AtomicU64::new(0)),
            victims: Mutex::new(VecDeque::new()),
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
            bypasses: AtomicU64::new(0),
        }
    }

    fn try_reserve_budget(&self, len: u64) -> bool {
        let mut current = self.accounted_bytes.load(Ordering::Acquire);
        loop {
            let Some(next) = current.checked_add(len) else {
                return false;
            };
            if next > self.max_bytes {
                return false;
            }
            match self.accounted_bytes.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return true,
                Err(observed) => current = observed,
            }
        }
    }

    fn evict_for_budget(&self, len: u64) -> bool {
        let max_attempts = self
            .victims
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .len();

        for _ in 0..max_attempts {
            let next_victim = self
                .victims
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .pop_front();
            let Some(victim) = next_victim else {
                break;
            };
            if !self.cache.contains_key(&victim) {
                continue;
            }
            self.cache.invalidate(&victim);
            self.cache.run_pending_tasks();
            if self.try_reserve_budget(len) {
                return true;
            }
        }
        false
    }

    fn record_victim(&self, key: TailCacheKey) {
        let mut victims = self
            .victims
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for _ in 0..VICTIM_PRUNE_STEP {
            if victims
                .front()
                .is_some_and(|front| !self.cache.contains_key(front))
            {
                victims.pop_front();
            } else {
                break;
            }
        }
        let retain_threshold = usize::try_from(self.cache.entry_count().saturating_mul(2))
            .unwrap_or(usize::MAX)
            .max(VICTIM_RETAIN_FLOOR);
        if victims.len() > retain_threshold {
            victims.retain(|candidate| self.cache.contains_key(candidate));
        }
        victims.push_back(key);
    }
}

#[derive(Debug, Default)]
pub struct TailSliceCache {
    inner: Option<EnabledTailCache>,
}

impl TailSliceCache {
    #[must_use]
    pub fn new(max_bytes: u64, max_slice: u64, inline_read_threshold: u64) -> Self {
        let inner = (max_bytes > 0)
            .then(|| EnabledTailCache::new(max_bytes, max_slice, inline_read_threshold));
        Self { inner }
    }

    #[must_use]
    pub fn is_enabled(&self) -> bool {
        self.inner.is_some()
    }

    #[must_use]
    pub fn effective_max_slice(&self) -> u64 {
        self.inner
            .as_ref()
            .map_or(0, |inner| inner.effective_max_slice)
    }

    #[must_use]
    pub fn is_eligible(&self, object_size: u64, logical_offset: u64, len: u64) -> bool {
        let Some(inner) = self.inner.as_ref() else {
            return false;
        };
        if len == 0 || len > inner.effective_max_slice {
            return false;
        }
        let Some(end) = logical_offset.checked_add(len) else {
            return false;
        };
        end <= object_size && end >= object_size.saturating_sub(inner.effective_max_slice)
    }

    pub fn get(&self, key: &TailCacheKey) -> Option<Bytes> {
        let inner = self.inner.as_ref()?;
        match inner.cache.get(key) {
            Some(bytes) => {
                inner.hits.fetch_add(1, Ordering::Relaxed);
                Some(bytes)
            }
            None => {
                inner.misses.fetch_add(1, Ordering::Relaxed);
                None
            }
        }
    }

    /// Synchronously reserve `len` bytes before allocating `ReservedSlice`.
    /// Returns `None` without modifying stats when disabled; when enabled,
    /// returns `None` (incrementing `bypasses`) if `len == 0`,
    /// `len > effective_max_slice`, or budget cannot accommodate `len` even after
    /// flushing pending Moka tasks and evicting idle resident victims.
    pub fn try_reserve_fill(&self, len: u64) -> Option<ReservedSlice> {
        let inner = self.inner.as_ref()?;
        if len == 0 || len > inner.effective_max_slice {
            inner.bypasses.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        let Ok(alloc_len) = usize::try_from(len) else {
            inner.bypasses.fetch_add(1, Ordering::Relaxed);
            return None;
        };

        let mut reserved = inner.try_reserve_budget(len);
        if !reserved {
            inner.cache.run_pending_tasks();
            reserved = inner.try_reserve_budget(len);
        }
        if !reserved {
            reserved = inner.evict_for_budget(len);
        }
        if !reserved {
            inner.bypasses.fetch_add(1, Ordering::Relaxed);
            return None;
        }

        let reservation = TailCacheReservation::from_parts(Arc::clone(&inner.accounted_bytes), len);
        let data = vec![0_u8; alloc_len];
        Some(ReservedSlice::from_parts(data, reservation))
    }

    /// Commit a filled `ReservedSlice` into Moka under `key`.
    /// If `key` already exists (duplicate race), drops the losing `ReservedSlice`
    /// and returns a clone of the winning cached `Bytes`.
    pub fn insert(&self, key: TailCacheKey, slice: ReservedSlice) -> Bytes {
        let Some(inner) = self.inner.as_ref() else {
            return Bytes::from_owner(slice);
        };

        let mut pending = Some(slice);
        let entry = inner
            .cache
            .entry(key)
            .or_insert_with(|| pending.take().map_or_else(Bytes::new, Bytes::from_owner));
        let is_fresh = entry.is_fresh();
        let value = entry.into_value();
        drop(pending);
        if is_fresh {
            inner.record_victim(key);
        }
        value
    }

    pub fn record_bypass(&self) {
        if let Some(inner) = self.inner.as_ref() {
            inner.bypasses.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn sync_pending_tasks(&self) {
        if let Some(inner) = self.inner.as_ref() {
            inner.cache.run_pending_tasks();
        }
    }

    #[must_use]
    pub fn stats(&self) -> TailCacheStats {
        let Some(inner) = self.inner.as_ref() else {
            return TailCacheStats::default();
        };
        TailCacheStats {
            hits: inner.hits.load(Ordering::Relaxed),
            misses: inner.misses.load(Ordering::Relaxed),
            bypasses: inner.bypasses.load(Ordering::Relaxed),
            entry_count: inner.cache.entry_count(),
            accounted_bytes: inner.accounted_bytes.load(Ordering::Acquire),
        }
    }
}
