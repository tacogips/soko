//! Server initialization helpers.

use std::{sync::Arc, time::Duration};

use soko_adapters::{MountBackendConfig, MountRegistry, MountedBucket, build_adapter};
use soko_auth::AuthStore;
use soko_storage::{CompactOptions, StorageEngine};
use tokio::{sync::oneshot, task::JoinHandle};

use crate::config::ServerConfig;

pub(crate) fn initialize_auth_and_mounts(
    config: &ServerConfig,
) -> anyhow::Result<(Option<Arc<AuthStore>>, MountRegistry)> {
    let auth_store = if let Some(path) = &config.auth_db {
        let store = Arc::new(AuthStore::open(path)?);
        if let Some((username, password)) = &config.admin_bootstrap {
            store.bootstrap_admin_if_empty(username, password)?;
        }
        Some(store)
    } else {
        None
    };

    let mounts = MountRegistry::new();
    for entry in &config.mounts {
        let adapter = build_adapter(&entry.config)?;
        mounts.upsert(MountedBucket {
            bucket: entry.bucket.clone(),
            public_read: entry.public_read,
            config: entry.config.clone(),
            adapter,
        });
    }
    if let Some(store) = &auth_store {
        for rec in store.list_mounts()? {
            if !rec.enabled || mounts.contains(&rec.bucket) {
                continue;
            }
            let backend_cfg: MountBackendConfig = serde_json::from_str(&rec.config_json)?;
            let adapter = build_adapter(&backend_cfg)?;
            mounts.upsert(MountedBucket {
                bucket: rec.bucket,
                public_read: rec.public_read,
                config: backend_cfg,
                adapter,
            });
        }
    }
    Ok((auth_store, mounts))
}

pub(crate) fn spawn_compaction_timer(
    engine: Arc<StorageEngine>,
    interval_secs: u64,
    min_dead_ratio: f64,
    mut shutdown: oneshot::Receiver<()>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(interval_secs));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        // Skip the immediate initial tick at startup.
        interval.tick().await;
        loop {
            tokio::select! {
                _ = &mut shutdown => break,
                _ = interval.tick() => {
                    let permit = tokio::select! {
                        _ = &mut shutdown => break,
                        acquired = engine
                            .write_maintenance_pool()
                            .acquire_batch(2, engine.fd_wait_timeout()) => match acquired {
                                Ok(permit) => permit,
                                Err(err) => {
                                    tracing::warn!(?err, "background compaction skipped: permit unavailable");
                                    continue;
                                }
                            },
                    };
                    let engine_clone = Arc::clone(&engine);
                    let result = tokio::task::spawn_blocking(move || {
                        engine_clone.run_compaction(
                            &CompactOptions {
                                min_dead_ratio,
                                force: false,
                                seal_active: false,
                            },
                            Some(permit),
                        )
                    })
                    .await;
                    match result {
                        Ok(Ok(_)) => {}
                        Ok(Err(err)) => tracing::warn!(?err, "background compaction failed"),
                        Err(err) => tracing::warn!(?err, "background compaction task failed"),
                    }
                }
            }
        }
    })
}
