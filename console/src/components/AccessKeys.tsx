import { For, Show, createEffect, createSignal } from "solid-js";
import { api, formatTime, type AccessKeySummary, type CreatedAccessKey } from "../api";

export default function AccessKeys() {
  const [keys, setKeys] = createSignal<AccessKeySummary[]>([]);
  const [description, setDescription] = createSignal("");
  const [canRead, setCanRead] = createSignal(true);
  const [canWrite, setCanWrite] = createSignal(true);
  const [canDelete, setCanDelete] = createSignal(true);
  const [canList, setCanList] = createSignal(true);
  const [canAdmin, setCanAdmin] = createSignal(false);
  const [scopeInput, setScopeInput] = createSignal("*");
  const [created, setCreated] = createSignal<CreatedAccessKey | null>(null);
  const [error, setError] = createSignal<string | null>(null);

  const loadKeys = async () => {
    setError(null);
    try {
      const res = await api.listKeys();
      setKeys(res.keys);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  createEffect(() => {
    void loadKeys();
  });

  const generateKey = async (e: Event) => {
    e.preventDefault();
    setError(null);
    const rawScope = scopeInput().trim();
    const scope: "*" | string[] =
      !rawScope || rawScope === "*"
        ? "*"
        : rawScope.split(",").map((s) => s.trim()).filter(Boolean);
    try {
      const res = await api.createKey({
        description: description().trim(),
        caps: {
          can_read: canRead(),
          can_write: canWrite(),
          can_delete: canDelete(),
          can_list: canList(),
          can_admin: canAdmin(),
        },
        scope,
      });
      setCreated(res);
      setDescription("");
      await loadKeys();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const toggle = async (k: AccessKeySummary) => {
    setError(null);
    try {
      await api.toggleKey(k.access_key_id, !k.enabled);
      await loadKeys();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const remove = async (id: string) => {
    setError(null);
    try {
      await api.deleteKey(id);
      await loadKeys();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <div>
      <div class="header-row">
        <h1>S3 Access Keys (SQLite)</h1>
        <button class="btn" onClick={() => void loadKeys()}>Refresh</button>
      </div>
      <Show when={error()}>{(e) => <div class="alert alert-error">{e()}</div>}</Show>

      <Show when={created()}>
        {(k) => (
          <div class="alert alert-ok">
            <strong>New S3 Access Key Created (save secret now — shown once):</strong>
            <pre class="code-box mono">{`export SOKO_ACCESS_KEY_ID="${k().access_key_id}"
export SOKO_SECRET_ACCESS_KEY="${k().secret_access_key}"
soko-client --endpoint http://127.0.0.1:9000 ls`}</pre>
          </div>
        )}
      </Show>

      <div class="card">
        <h2>Generate Access Key</h2>
        <form onSubmit={(e) => void generateKey(e)}>
          <div class="form-grid">
            <div class="field">
              <label>Description</label>
              <input class="input" value={description()} onInput={(e) => setDescription(e.currentTarget.value)} placeholder="analytics-reader" />
            </div>
            <div class="field">
              <label>Bucket Scope (* or comma-separated)</label>
              <input class="input mono" value={scopeInput()} onInput={(e) => setScopeInput(e.currentTarget.value)} />
            </div>
          </div>
          <div style="display: flex; gap: 14px; flex-wrap: wrap; margin-bottom: 12px;">
            <label><input type="checkbox" checked={canRead()} onChange={(e) => setCanRead(e.currentTarget.checked)} /> read</label>
            <label><input type="checkbox" checked={canWrite()} onChange={(e) => setCanWrite(e.currentTarget.checked)} /> write</label>
            <label><input type="checkbox" checked={canDelete()} onChange={(e) => setCanDelete(e.currentTarget.checked)} /> delete</label>
            <label><input type="checkbox" checked={canList()} onChange={(e) => setCanList(e.currentTarget.checked)} /> list</label>
            <label><input type="checkbox" checked={canAdmin()} onChange={(e) => setCanAdmin(e.currentTarget.checked)} /> admin</label>
          </div>
          <button class="btn btn-primary" type="submit">Generate Key</button>
        </form>
      </div>

      <div class="card">
        <h2>Active &amp; Revoked Keys</h2>
        <table class="table">
          <thead>
            <tr>
              <th>Access Key ID</th>
              <th>Description</th>
              <th>Scope</th>
              <th>Status</th>
              <th>Created</th>
              <th />
            </tr>
          </thead>
          <tbody>
            <For each={keys()} fallback={<tr><td colspan="6" style="color: var(--muted);">No SQLite access keys yet.</td></tr>}>
              {(k) => (
                <tr>
                  <td class="mono">{k.access_key_id}</td>
                  <td>{k.description || "-"}</td>
                  <td class="mono">{Array.isArray(k.buckets) ? k.buckets.join(", ") : "*"}</td>
                  <td>{k.enabled ? "enabled" : "disabled"}</td>
                  <td>{formatTime(k.created_at)}</td>
                  <td style="white-space: nowrap;">
                    <button class="btn btn-sm" style="margin-right: 6px;" onClick={() => void toggle(k)}>
                      {k.enabled ? "Disable" : "Enable"}
                    </button>
                    <button class="btn btn-sm btn-danger" onClick={() => void remove(k.access_key_id)}>
                      Delete
                    </button>
                  </td>
                </tr>
              )}
            </For>
          </tbody>
        </table>
      </div>
    </div>
  );
}
