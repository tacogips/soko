import { For, Show, createEffect, createSignal } from "solid-js";
import {
  api,
  formatTime,
  type BucketSummary,
  type MountBackendConfig,
  type MountSummary,
  type SftpAuthConfig,
  type SftpHostKeyPolicy,
} from "../api";

interface Props {
  isAdmin: boolean;
  onOpenBucket: (bucket: string) => void;
}

export default function BucketsMounts(props: Props) {
  const [buckets, setBuckets] = createSignal<BucketSummary[]>([]);
  const [mounts, setMounts] = createSignal<MountSummary[]>([]);
  const [newBucket, setNewBucket] = createSignal("");

  // Mount form state
  const [mountBucket, setMountBucket] = createSignal("");
  const [adapterKind, setAdapterKind] = createSignal<"local_dir" | "sftp">("local_dir");
  const [readOnly, setReadOnly] = createSignal(false);
  const [publicRead, setPublicRead] = createSignal(false);
  const [rootPath, setRootPath] = createSignal("");

  // SFTP fields (env-var auth default)
  const [sftpHost, setSftpHost] = createSignal("127.0.0.1");
  const [sftpPort, setSftpPort] = createSignal(22);
  const [sftpUser, setSftpUser] = createSignal("");
  const [sftpRemoteRoot, setSftpRemoteRoot] = createSignal("/");
  const [sftpAuthKind, setSftpAuthKind] = createSignal<"password_env" | "private_key" | "private_key_env" | "password">("password_env");
  const [sftpEnvVar, setSftpEnvVar] = createSignal("SOKO_SFTP_PASSWORD");
  const [sftpKeyPath, setSftpKeyPath] = createSignal("");
  const [sftpPassphraseEnv, setSftpPassphraseEnv] = createSignal("");
  const [sftpPassword, setSftpPassword] = createSignal("");
  const [sftpHostKeyKind, setSftpHostKeyKind] = createSignal<"strict" | "accept_any">("strict");
  const [sftpFingerprint, setSftpFingerprint] = createSignal("");

  const [error, setError] = createSignal<string | null>(null);
  const [notice, setNotice] = createSignal<string | null>(null);

  const loadAll = async () => {
    setError(null);
    try {
      const b = await api.listBuckets();
      setBuckets(b.buckets);
      if (props.isAdmin) {
        const m = await api.listMounts();
        setMounts(m.mounts);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  createEffect(() => {
    void loadAll();
  });

  const createNativeBucket = async (e: Event) => {
    e.preventDefault();
    setError(null);
    setNotice(null);
    try {
      await api.createBucket(newBucket().trim());
      setNewBucket("");
      setNotice("Native bucket created.");
      await loadAll();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const deleteNativeBucket = async (name: string) => {
    setError(null);
    setNotice(null);
    try {
      await api.deleteBucket(name);
      setNotice(`Deleted bucket ${name}.`);
      await loadAll();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const saveMount = async (e: Event) => {
    e.preventDefault();
    setError(null);
    setNotice(null);
    let config: MountBackendConfig;
    if (adapterKind() === "local_dir") {
      config = { kind: "local_dir", root_path: rootPath().trim(), read_only: readOnly() };
    } else {
      let auth: SftpAuthConfig;
      if (sftpAuthKind() === "password_env") {
        auth = { kind: "password_env", env_var: sftpEnvVar().trim() };
      } else if (sftpAuthKind() === "private_key") {
        auth = {
          kind: "private_key",
          private_key_path: sftpKeyPath().trim(),
          passphrase_env: sftpPassphraseEnv().trim() || null,
        };
      } else if (sftpAuthKind() === "private_key_env") {
        auth = {
          kind: "private_key_env",
          env_var: sftpEnvVar().trim(),
          passphrase_env: sftpPassphraseEnv().trim() || null,
        };
      } else {
        auth = { kind: "password", password: sftpPassword() };
      }
      const host_key_policy: SftpHostKeyPolicy =
        sftpHostKeyKind() === "strict"
          ? { kind: "strict", sha256_fingerprint: sftpFingerprint().trim() }
          : { kind: "accept_any" };
      config = {
        kind: "sftp",
        host: sftpHost().trim(),
        port: Number(sftpPort()),
        username: sftpUser().trim(),
        auth,
        remote_root: sftpRemoteRoot().trim() || "/",
        read_only: readOnly(),
        host_key_policy,
      };
    }

    try {
      await api.upsertMount({ bucket: mountBucket().trim(), public_read: publicRead(), config });
      setMountBucket("");
      setSftpPassword("");
      setNotice("Adapter mount saved to SQLite and activated on S3 protocol.");
      await loadAll();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const testMount = async (bucket: string) => {
    setError(null);
    setNotice(null);
    try {
      const res = await api.testMount(bucket);
      setNotice(`Mount "${bucket}" health check: ${res.status}`);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const removeMount = async (bucket: string) => {
    setError(null);
    setNotice(null);
    try {
      await api.deleteMount(bucket);
      setNotice(`Unmounted "${bucket}".`);
      await loadAll();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <div>
      <div class="header-row">
        <h1>Buckets &amp; Storage Adapter Mounts</h1>
        <button class="btn" onClick={() => void loadAll()}>Refresh</button>
      </div>
      <Show when={error()}>{(e) => <div class="alert alert-error">{e()}</div>}</Show>
      <Show when={notice()}>{(n) => <div class="alert alert-ok">{n()}</div>}</Show>

      <div class="card">
        <h2>Create Native Bucket</h2>
        <form class="form-grid" onSubmit={(e) => void createNativeBucket(e)}>
          <div class="field">
            <label>Bucket Name (DNS lowercase)</label>
            <input class="input" value={newBucket()} onInput={(e) => setNewBucket(e.currentTarget.value)} required placeholder="my-bucket" />
          </div>
          <div class="field" style="display: flex; align-items: flex-end;">
            <button class="btn btn-primary" type="submit">Create Bucket</button>
          </div>
        </form>
      </div>

      <Show when={props.isAdmin}>
        <div class="card">
          <h2>Mount Local Directory or SFTP Connection as S3 Bucket</h2>
          <form onSubmit={(e) => void saveMount(e)}>
            <div class="form-grid">
              <div class="field">
                <label>S3 Bucket Name</label>
                <input class="input" value={mountBucket()} onInput={(e) => setMountBucket(e.currentTarget.value)} required placeholder="shared-docs" />
              </div>
              <div class="field">
                <label>Adapter Kind</label>
                <select class="select" value={adapterKind()} onChange={(e) => setAdapterKind(e.currentTarget.value as "local_dir" | "sftp")}>
                  <option value="local_dir">Local Directory</option>
                  <option value="sftp">SFTP Server</option>
                </select>
              </div>
              <div class="field" style="display: flex; gap: 14px; align-items: flex-end; padding-bottom: 6px;">
                <label style="display: flex; align-items: center; gap: 6px; margin: 0;">
                  <input type="checkbox" checked={readOnly()} onChange={(e) => setReadOnly(e.currentTarget.checked)} /> Read-Only
                </label>
                <label style="display: flex; align-items: center; gap: 6px; margin: 0;">
                  <input type="checkbox" checked={publicRead()} onChange={(e) => setPublicRead(e.currentTarget.checked)} /> Public Read
                </label>
              </div>
            </div>

            <Show when={adapterKind() === "local_dir"}>
              <div class="form-grid">
                <div class="field">
                  <label>Local Root Directory Path</label>
                  <input class="input" value={rootPath()} onInput={(e) => setRootPath(e.currentTarget.value)} required placeholder="/srv/shared-files" />
                </div>
              </div>
            </Show>

            <Show when={adapterKind() === "sftp"}>
              <div class="form-grid">
                <div class="field">
                  <label>SFTP Host</label>
                  <input class="input" value={sftpHost()} onInput={(e) => setSftpHost(e.currentTarget.value)} required />
                </div>
                <div class="field">
                  <label>Port</label>
                  <input class="input" type="number" value={sftpPort()} onInput={(e) => setSftpPort(Number(e.currentTarget.value))} required />
                </div>
                <div class="field">
                  <label>Username</label>
                  <input class="input" value={sftpUser()} onInput={(e) => setSftpUser(e.currentTarget.value)} required />
                </div>
                <div class="field">
                  <label>Remote Root</label>
                  <input class="input" value={sftpRemoteRoot()} onInput={(e) => setSftpRemoteRoot(e.currentTarget.value)} required />
                </div>
                <div class="field">
                  <label>Auth Mode (Env Var Recommended)</label>
                  <select class="select" value={sftpAuthKind()} onChange={(e) => setSftpAuthKind(e.currentTarget.value as "password_env" | "private_key" | "private_key_env" | "password")}>
                    <option value="password_env">Password from Env Var</option>
                    <option value="private_key">Private Key Path</option>
                    <option value="private_key_env">Private Key from Env Var</option>
                    <option value="password">Inline Password</option>
                  </select>
                </div>
                <Show when={sftpAuthKind() === "password_env" || sftpAuthKind() === "private_key_env"}>
                  <div class="field">
                    <label>Env Var Name</label>
                    <input class="input mono" value={sftpEnvVar()} onInput={(e) => setSftpEnvVar(e.currentTarget.value)} required />
                  </div>
                </Show>
                <Show when={sftpAuthKind() === "private_key"}>
                  <div class="field">
                    <label>Private Key Path</label>
                    <input class="input mono" value={sftpKeyPath()} onInput={(e) => setSftpKeyPath(e.currentTarget.value)} required placeholder="/etc/soko/id_ed25519" />
                  </div>
                </Show>
                <Show when={sftpAuthKind() === "private_key" || sftpAuthKind() === "private_key_env"}>
                  <div class="field">
                    <label>Passphrase Env Var (Optional)</label>
                    <input class="input mono" value={sftpPassphraseEnv()} onInput={(e) => setSftpPassphraseEnv(e.currentTarget.value)} placeholder="SOKO_SFTP_KEY_PASSPHRASE" />
                  </div>
                </Show>
                <Show when={sftpAuthKind() === "password"}>
                  <div class="field">
                    <label>Password</label>
                    <input class="input" type="password" value={sftpPassword()} onInput={(e) => setSftpPassword(e.currentTarget.value)} required />
                  </div>
                </Show>
                <div class="field">
                  <label>Host Key Verification</label>
                  <select class="select" value={sftpHostKeyKind()} onChange={(e) => setSftpHostKeyKind(e.currentTarget.value as "strict" | "accept_any")}>
                    <option value="strict">Strict SHA-256 Fingerprint</option>
                    <option value="accept_any">Accept Any (Dev Only)</option>
                  </select>
                </div>
                <Show when={sftpHostKeyKind() === "strict"}>
                  <div class="field">
                    <label>SHA-256 Fingerprint</label>
                    <input class="input mono" value={sftpFingerprint()} onInput={(e) => setSftpFingerprint(e.currentTarget.value)} required placeholder="SHA256:..." />
                  </div>
                </Show>
              </div>
            </Show>

            <button class="btn btn-primary" type="submit">Save &amp; Mount Adapter</button>
          </form>
        </div>
      </Show>

      <div class="card">
        <h2>All Buckets</h2>
        <table class="table">
          <thead>
            <tr>
              <th>Bucket</th>
              <th>Kind</th>
              <th>Created</th>
              <th />
            </tr>
          </thead>
          <tbody>
            <For each={buckets()}>
              {(b) => (
                <tr>
                  <td class="mono">{b.name}</td>
                  <td>
                    <span class={`badge badge-${b.kind}`}>{b.kind}</span>
                    <Show when={b.read_only}><span class="badge badge-ro">ro</span></Show>
                  </td>
                  <td>{formatTime(b.created_at)}</td>
                  <td style="white-space: nowrap;">
                    <button class="btn btn-sm" style="margin-right: 6px;" onClick={() => props.onOpenBucket(b.name)}>Browse</button>
                    <Show when={b.kind === "native"}>
                      <button class="btn btn-sm btn-danger" onClick={() => void deleteNativeBucket(b.name)}>Delete</button>
                    </Show>
                  </td>
                </tr>
              )}
            </For>
          </tbody>
        </table>
      </div>

      <Show when={props.isAdmin && mounts().length > 0}>
        <div class="card">
          <h2>Configured Adapter Mounts (SQLite)</h2>
          <table class="table">
            <thead>
              <tr>
                <th>Bucket</th>
                <th>Target</th>
                <th />
              </tr>
            </thead>
            <tbody>
              <For each={mounts()}>
                {(m) => (
                  <tr>
                    <td class="mono">{m.bucket}</td>
                    <td class="mono">
                      {m.config.kind === "local_dir"
                        ? m.config.root_path
                        : `${m.config.username}@${m.config.host}:${m.config.port}${m.config.remote_root} (${m.config.auth.kind})`}
                    </td>
                    <td style="white-space: nowrap;">
                      <button class="btn btn-sm" style="margin-right: 6px;" onClick={() => void testMount(m.bucket)}>Test Connection</button>
                      <button class="btn btn-sm btn-danger" onClick={() => void removeMount(m.bucket)}>Unmount</button>
                    </td>
                  </tr>
                )}
              </For>
            </tbody>
          </table>
        </div>
      </Show>
    </div>
  );
}
