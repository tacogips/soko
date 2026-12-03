use crate::meta::{ObjectLocation, ObjectMeta};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FileKey {
    Blob([u8; 16]),
    Segment(u32),
}
impl From<&ObjectLocation> for FileKey {
    fn from(location: &ObjectLocation) -> Self {
        match location {
            ObjectLocation::Blob { blob_id } => Self::Blob(*blob_id),
            ObjectLocation::Packed { segment_id, .. } => Self::Segment(*segment_id),
        }
    }
}
#[derive(Debug, Default)]
struct Entry {
    readers: usize,
    pending: bool,
}
#[derive(Clone, Default)]
pub struct LeaseTable {
    entries: Arc<Mutex<HashMap<FileKey, Entry>>>,
}
#[derive(Debug)]
pub struct LocationLease {
    key: FileKey,
    entries: Arc<Mutex<HashMap<FileKey, Entry>>>,
}
#[derive(Debug)]
pub struct PinnedObject {
    pub meta: Arc<ObjectMeta>,
    _lease: LocationLease,
}
impl LeaseTable {
    pub fn pin(&self, meta: Arc<ObjectMeta>) -> PinnedObject {
        let key = FileKey::from(&meta.location);
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        entries.entry(key).or_default().readers += 1;
        PinnedObject {
            meta,
            _lease: LocationLease {
                key,
                entries: Arc::clone(&self.entries),
            },
        }
    }
    pub fn mark_pending(&self, key: FileKey) {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        entries.entry(key).or_default().pending = true;
    }
    #[must_use]
    pub fn can_reclaim(&self, key: FileKey) -> bool {
        let entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        entries
            .get(&key)
            .is_some_and(|entry| entry.pending && entry.readers == 0)
    }
    pub fn clear_reclaimed(&self, key: FileKey) {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if entries
            .get(&key)
            .is_some_and(|entry| entry.pending && entry.readers == 0)
        {
            entries.remove(&key);
        }
    }
}
impl Drop for LocationLease {
    fn drop(&mut self) {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = entries.get_mut(&self.key) {
            entry.readers -= 1;
            if entry.readers == 0 && !entry.pending {
                entries.remove(&self.key);
            }
        }
    }
}
