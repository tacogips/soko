import { For, Show, createEffect, createSignal } from "solid-js";
import { api, formatBytes, formatTime, type BucketSummary, type ListObjectsResponse, type ObjectEntry } from "../api";

interface Props {
  selectedBucket: string | null;
  onSelectBucket: (bucket: string | null) => void;
}

export default function ObjectBrowser(props: Props) {
  const [buckets, setBuckets] = createSignal<BucketSummary[]>([]);
  const [prefix, setPrefix] = createSignal("");
  const [filterText, setFilterText] = createSignal("");
  const [listing, setListing] = createSignal<ListObjectsResponse | null>(null);
  const [selectedObject, setSelectedObject] = createSignal<ObjectEntry | null>(null);
  const [previewText, setPreviewText] = createSignal<string | null>(null);
  const [dragging, setDragging] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const [notice, setNotice] = createSignal<string | null>(null);

  const activeBucketMeta = () => buckets().find((b) => b.name === props.selectedBucket) || null;

  const loadBuckets = async () => {
    setError(null);
    try {
      const res = await api.listBuckets();
      setBuckets(res.buckets);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const loadObjects = async (bucket: string, pfx: string, token?: string) => {
    setError(null);
    try {
      const res = await api.listObjects(bucket, pfx, token);
      if (token && listing()) {
        const prev = listing()!;
        setListing({
          ...res,
          objects: [...prev.objects, ...res.objects],
          common_prefixes: Array.from(new Set([...prev.common_prefixes, ...res.common_prefixes])),
        });
      } else {
        setListing(res);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  createEffect(() => {
    void loadBuckets();
  });

  createEffect(() => {
    const b = props.selectedBucket;
    const p = prefix();
    setSelectedObject(null);
    setPreviewText(null);
    if (b) {
      void loadObjects(b, p);
    } else {
      setListing(null);
    }
  });

  const inspectObject = async (obj: ObjectEntry) => {
    setSelectedObject(obj);
    setPreviewText(null);
    const b = props.selectedBucket;
    if (!b) return;
    const ct = obj.content_type.toLowerCase();
    if (
      obj.size <= 262_144 &&
      (ct.startsWith("text/") || ct.includes("json") || ct.includes("xml") || ct.includes("yaml") || ct.includes("javascript"))
    ) {
      try {
        const resp = await fetch(api.objectUrl(b, obj.key), { credentials: "same-origin" });
        if (resp.ok) setPreviewText(await resp.text());
      } catch {
        // Ignore preview fetch errors
      }
    }
  };

  const uploadFiles = async (files: FileList | null) => {
    const b = props.selectedBucket;
    if (!b || !files || files.length === 0) return;
    setError(null);
    setNotice(null);
    try {
      for (const file of Array.from(files)) {
        const key = `${prefix()}${file.name}`;
        await api.uploadObject(b, key, file, file.type || "application/octet-stream");
      }
      setNotice(`Uploaded ${files.length} file(s).`);
      await loadObjects(b, prefix());
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const removeObject = async (key: string) => {
    const b = props.selectedBucket;
    if (!b) return;
    setError(null);
    try {
      await api.deleteObject(b, key);
      if (selectedObject()?.key === key) setSelectedObject(null);
      await loadObjects(b, prefix());
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const breadcrumbs = () => {
    const parts = prefix().split("/").filter(Boolean);
    const out: { label: string; value: string }[] = [];
    let acc = "";
    for (const part of parts) {
      acc += `${part}/`;
      out.push({ label: part, value: acc });
    }
    return out;
  };

  const filteredObjects = () => {
    const q = filterText().trim().toLowerCase();
    const list = listing()?.objects || [];
    if (!q) return list;
    return list.filter((o) => o.key.toLowerCase().includes(q));
  };

  return (
    <div>
      <div class="header-row">
        <h1>Object Browser</h1>
        <button
          class="btn"
          onClick={() => {
            void loadBuckets();
            if (props.selectedBucket) void loadObjects(props.selectedBucket, prefix());
          }}
        >
          Refresh
        </button>
      </div>
      <Show when={error()}>{(e) => <div class="alert alert-error">{e()}</div>}</Show>
      <Show when={notice()}>{(n) => <div class="alert alert-ok">{n()}</div>}</Show>

      <Show
        when={props.selectedBucket}
        fallback={
          <div class="card">
            <h2>Buckets</h2>
            <table class="table">
              <thead>
                <tr>
                  <th>Bucket</th>
                  <th>Backend</th>
                  <th>Access</th>
                  <th>Created</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                <For each={buckets()} fallback={<tr><td colspan="5" style="color: var(--muted);">No buckets yet. Create a bucket or mount a LocalDir/SFTP adapter in Buckets &amp; Mounts.</td></tr>}>
                  {(b) => (
                    <tr>
                      <td class="mono">{b.name}</td>
                      <td>
                        <span class={`badge badge-${b.kind}`}>{b.kind}</span>
                      </td>
                      <td>
                        <Show when={b.read_only}><span class="badge badge-ro">read-only</span></Show>
                        <Show when={b.public_read}><span class="badge badge-pub">public-read</span></Show>
                        <Show when={!b.read_only && !b.public_read}><span style="color: var(--muted);">private rw</span></Show>
                      </td>
                      <td>{formatTime(b.created_at)}</td>
                      <td>
                        <button
                          class="btn btn-sm btn-primary"
                          onClick={() => {
                            setPrefix("");
                            props.onSelectBucket(b.name);
                          }}
                        >
                          Browse
                        </button>
                      </td>
                    </tr>
                  )}
                </For>
              </tbody>
            </table>
          </div>
        }
      >
        {(bucket) => (
          <div>
            <div class="breadcrumbs">
              <button class="crumb" onClick={() => { setPrefix(""); props.onSelectBucket(null); }}>
                Buckets
              </button>
              <span>/</span>
              <button class="crumb" onClick={() => setPrefix("")}>
                {bucket()}
              </button>
              <For each={breadcrumbs()}>
                {(c) => (
                  <>
                    <span>/</span>
                    <button class="crumb" onClick={() => setPrefix(c.value)}>
                      {c.label}
                    </button>
                  </>
                )}
              </For>
              <Show when={activeBucketMeta()}>
                {(meta) => <span class={`badge badge-${meta().kind}`} style="margin-left: 8px;">{meta().kind}</span>}
              </Show>
            </div>

            <Show when={!activeBucketMeta()?.read_only}>
              <div
                class={`dropzone ${dragging() ? "active" : ""}`}
                onDragOver={(e) => { e.preventDefault(); setDragging(true); }}
                onDragLeave={() => setDragging(false)}
                onDrop={(e) => {
                  e.preventDefault();
                  setDragging(false);
                  void uploadFiles(e.dataTransfer?.files ?? null);
                }}
              >
                Drop files here to upload to <span class="mono">s3://{bucket()}/{prefix()}</span> or{" "}
                <label class="btn btn-sm" style="margin-left: 6px; display: inline-block;">
                  Choose Files
                  <input
                    type="file"
                    multiple
                    style="display: none;"
                    onChange={(e) => {
                      void uploadFiles(e.currentTarget.files);
                      e.currentTarget.value = "";
                    }}
                  />
                </label>
              </div>
            </Show>

            <div class="browser-split">
              <div class="card">
                <div class="header-row" style="margin-bottom: 10px;">
                  <input
                    class="input"
                    style="max-width: 280px;"
                    placeholder="Filter keys in current view..."
                    value={filterText()}
                    onInput={(e) => setFilterText(e.currentTarget.value)}
                  />
                </div>
                <table class="table">
                  <thead>
                    <tr>
                      <th>Name</th>
                      <th>Size</th>
                      <th>Modified</th>
                      <th />
                    </tr>
                  </thead>
                  <tbody>
                    <For each={listing()?.common_prefixes || []}>
                      {(cp) => (
                        <tr>
                          <td colspan="3">
                            <button class="crumb mono" onClick={() => setPrefix(cp)}>
                              [DIR] {cp.slice(prefix().length)}
                            </button>
                          </td>
                          <td />
                        </tr>
                      )}
                    </For>
                    <For
                      each={filteredObjects()}
                      fallback={
                        <Show when={(listing()?.common_prefixes || []).length === 0}>
                          <tr><td colspan="4" style="color: var(--muted);">Empty prefix.</td></tr>
                        </Show>
                      }
                    >
                      {(obj) => (
                        <tr>
                          <td>
                            <button class="crumb mono" onClick={() => void inspectObject(obj)}>
                              {obj.key.slice(prefix().length) || obj.key}
                            </button>
                          </td>
                          <td>{formatBytes(obj.size)}</td>
                          <td>{formatTime(obj.last_modified)}</td>
                          <td style="white-space: nowrap;">
                            <a
                              class="btn btn-sm"
                              style="text-decoration: none; margin-right: 6px;"
                              href={api.objectUrl(bucket(), obj.key)}
                              download={obj.key.split("/").pop() || obj.key}
                            >
                              Download
                            </a>
                            <Show when={!activeBucketMeta()?.read_only}>
                              <button class="btn btn-sm btn-danger" onClick={() => void removeObject(obj.key)}>
                                Delete
                              </button>
                            </Show>
                          </td>
                        </tr>
                      )}
                    </For>
                  </tbody>
                </table>
                <Show when={listing()?.is_truncated && listing()?.next_continuation_token}>
                  <div style="margin-top: 12px;">
                    <button
                      class="btn"
                      onClick={() => void loadObjects(bucket(), prefix(), listing()!.next_continuation_token!)}
                    >
                      Load More
                    </button>
                  </div>
                </Show>
              </div>

              <div class="card">
                <h2>Object Inspector</h2>
                <Show when={selectedObject()} fallback={<p style="color: var(--muted);">Select an object to inspect metadata and preview content.</p>}>
                  {(obj) => (
                    <div>
                      <div class="mono" style="word-break: break-all; margin-bottom: 10px;">{obj().key}</div>
                      <div style="font-size: 12px; color: var(--muted); display: grid; gap: 4px;">
                        <div>Size: <strong style="color: var(--text);">{formatBytes(obj().size)}</strong></div>
                        <div>Type: <strong style="color: var(--text);">{obj().content_type}</strong></div>
                        <div>ETag: <span class="mono">{obj().etag}</span></div>
                        <div>Modified: {formatTime(obj().last_modified)}</div>
                      </div>
                      <Show when={obj().content_type.startsWith("image/")}>
                        <div class="preview-box">
                          <img src={api.objectUrl(bucket(), obj().key)} alt={obj().key} />
                        </div>
                      </Show>
                      <Show when={obj().content_type === "application/pdf"}>
                        <div class="preview-box">
                          <iframe src={api.objectUrl(bucket(), obj().key)} title={obj().key} />
                        </div>
                      </Show>
                      <Show when={previewText() !== null}>
                        <div class="preview-box">
                          <pre>{previewText()}</pre>
                        </div>
                      </Show>
                    </div>
                  )}
                </Show>
              </div>
            </div>
          </div>
        )}
      </Show>
    </div>
  );
}
