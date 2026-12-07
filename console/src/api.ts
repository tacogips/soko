export type UserRole = "admin" | "user";

export interface UserSummary {
  id: number;
  username: string;
  role: UserRole;
  enabled: boolean;
  created_at: number;
}

export interface AuthStatus {
  initialized: boolean;
  authenticated: boolean;
  user: UserSummary | null;
}

export interface BucketSummary {
  name: string;
  kind: "native" | "local_dir" | "sftp";
  read_only: boolean;
  public_read: boolean;
  created_at: number;
}

export interface ObjectEntry {
  key: string;
  size: number;
  etag: string;
  last_modified: number;
  content_type: string;
}

export interface ListObjectsResponse {
  bucket: string;
  prefix: string;
  objects: ObjectEntry[];
  common_prefixes: string[];
  is_truncated: boolean;
  next_continuation_token: string | null;
}

export interface AccessKeySummary {
  access_key_id: string;
  caps: {
    can_read: boolean;
    can_write: boolean;
    can_delete: boolean;
    can_list: boolean;
    can_admin: boolean;
  };
  buckets: string[] | "*";
  description: string;
  enabled: boolean;
  created_at: number;
}

export interface CreatedAccessKey {
  access_key_id: string;
  secret_access_key: string;
  description: string;
}

export type SftpAuthConfig =
  | { kind: "password_env"; env_var: string }
  | { kind: "password"; password: string }
  | { kind: "private_key"; private_key_path: string; passphrase_env?: string | null }
  | { kind: "private_key_env"; env_var: string; passphrase_env?: string | null };

export type SftpHostKeyPolicy =
  | { kind: "strict"; sha256_fingerprint: string }
  | { kind: "accept_any" };

export type MountBackendConfig =
  | { kind: "local_dir"; root_path: string; read_only: boolean }
  | {
      kind: "sftp";
      host: string;
      port: number;
      username: string;
      auth: SftpAuthConfig;
      remote_root: string;
      read_only: boolean;
      host_key_policy: SftpHostKeyPolicy;
    };

export interface MountSummary {
  bucket: string;
  adapter_kind: string;
  public_read: boolean;
  read_only: boolean;
  config: MountBackendConfig;
  created_at: number;
}

async function requestJson<T>(path: string, init: RequestInit = {}): Promise<T> {
  const headers = new Headers(init.headers);
  if (init.body && typeof init.body === "string" && !headers.has("Content-Type")) {
    headers.set("Content-Type", "application/json");
  }
  const resp = await fetch(path, { ...init, headers, credentials: "same-origin" });
  const text = await resp.text();
  let parsed: unknown = null;
  if (text) {
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = { error: text };
    }
  }
  if (!resp.ok) {
    const msg =
      (parsed && typeof parsed === "object" && "error" in parsed && typeof (parsed as { error: unknown }).error === "string"
        ? (parsed as { error: string }).error
        : `HTTP ${resp.status}`);
    throw new Error(msg);
  }
  return parsed as T;
}

export const api = {
  authStatus: () => requestJson<AuthStatus>("/api/auth/status"),
  authSetup: (username: string, password: string) =>
    requestJson<{ user: UserSummary }>("/api/auth/setup", {
      method: "POST",
      body: JSON.stringify({ username, password }),
    }),
  authLogin: (username: string, password: string) =>
    requestJson<{ user: UserSummary }>("/api/auth/login", {
      method: "POST",
      body: JSON.stringify({ username, password }),
    }),
  authLogout: () => requestJson<{ ok: boolean }>("/api/auth/logout", { method: "POST" }),

  listBuckets: () => requestJson<{ buckets: BucketSummary[] }>("/api/buckets"),
  createBucket: (name: string) =>
    requestJson<{ bucket: string }>("/api/buckets", {
      method: "POST",
      body: JSON.stringify({ name }),
    }),
  deleteBucket: (name: string) =>
    requestJson<{ ok: boolean }>(`/api/buckets/${encodeURIComponent(name)}`, {
      method: "DELETE",
    }),

  listObjects: (bucket: string, prefix: string, continuationToken?: string) => {
    const params = new URLSearchParams({ prefix, delimiter: "/" });
    if (continuationToken) params.set("continuation_token", continuationToken);
    return requestJson<ListObjectsResponse>(
      `/api/buckets/${encodeURIComponent(bucket)}/objects?${params.toString()}`,
    );
  },
  objectUrl: (bucket: string, key: string) =>
    `/api/buckets/${encodeURIComponent(bucket)}/object?key=${encodeURIComponent(key)}`,
  uploadObject: async (bucket: string, key: string, file: File | Blob, contentType?: string) => {
    const headers: Record<string, string> = {};
    if (contentType) headers["Content-Type"] = contentType;
    const resp = await fetch(api.objectUrl(bucket, key), {
      method: "PUT",
      headers,
      body: file,
      credentials: "same-origin",
    });
    if (!resp.ok) {
      const text = await resp.text();
      throw new Error(text || `Upload failed (${resp.status})`);
    }
    return resp.json();
  },
  deleteObject: (bucket: string, key: string) =>
    requestJson<{ ok: boolean }>(api.objectUrl(bucket, key), { method: "DELETE" }),

  listKeys: () => requestJson<{ keys: AccessKeySummary[] }>("/api/keys"),
  createKey: (payload: {
    description: string;
    caps: AccessKeySummary["caps"];
    scope: "*" | string[];
  }) =>
    requestJson<CreatedAccessKey>("/api/keys", {
      method: "POST",
      body: JSON.stringify(payload),
    }),
  toggleKey: (id: string, enabled: boolean) =>
    requestJson<{ ok: boolean }>(`/api/keys/${encodeURIComponent(id)}`, {
      method: "PATCH",
      body: JSON.stringify({ enabled }),
    }),
  deleteKey: (id: string) =>
    requestJson<{ ok: boolean }>(`/api/keys/${encodeURIComponent(id)}`, { method: "DELETE" }),

  listMounts: () => requestJson<{ mounts: MountSummary[] }>("/api/mounts"),
  upsertMount: (payload: { bucket: string; public_read: boolean; config: MountBackendConfig }) =>
    requestJson<{ mount: MountSummary }>("/api/mounts", {
      method: "POST",
      body: JSON.stringify(payload),
    }),
  deleteMount: (bucket: string) =>
    requestJson<{ ok: boolean }>(`/api/mounts/${encodeURIComponent(bucket)}`, { method: "DELETE" }),
  testMount: (bucket: string) =>
    requestJson<{ ok: boolean; status: string }>(`/api/mounts/${encodeURIComponent(bucket)}/test`, {
      method: "POST",
    }),

  listUsers: () => requestJson<{ users: UserSummary[] }>("/api/users"),
  createUser: (username: string, password: string, role: UserRole) =>
    requestJson<{ user: UserSummary }>("/api/users", {
      method: "POST",
      body: JSON.stringify({ username, password, role }),
    }),
  updateUserPassword: (username: string, password: string) =>
    requestJson<{ ok: boolean }>(`/api/users/${encodeURIComponent(username)}/password`, {
      method: "PATCH",
      body: JSON.stringify({ password }),
    }),
  deleteUser: (username: string) =>
    requestJson<{ ok: boolean }>(`/api/users/${encodeURIComponent(username)}`, { method: "DELETE" }),
};

export function formatBytes(bytes: number): string {
  if (bytes === 0) return "0 B";
  const units = ["B", "KiB", "MiB", "GiB", "TiB"];
  const idx = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  const val = bytes / 1024 ** idx;
  return `${val >= 10 || idx === 0 ? val.toFixed(0) : val.toFixed(1)} ${units[idx]}`;
}

export function formatTime(epochSecs: number): string {
  if (!epochSecs) return "-";
  return new Date(epochSecs * 1000).toLocaleString();
}
