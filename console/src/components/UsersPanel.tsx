import { For, Show, createEffect, createSignal } from "solid-js";
import { api, formatTime, type UserRole, type UserSummary } from "../api";

interface Props {
  currentUsername: string;
}

export default function UsersPanel(props: Props) {
  const [users, setUsers] = createSignal<UserSummary[]>([]);
  const [username, setUsername] = createSignal("");
  const [password, setPassword] = createSignal("");
  const [role, setRole] = createSignal<UserRole>("user");
  const [error, setError] = createSignal<string | null>(null);
  const [notice, setNotice] = createSignal<string | null>(null);

  const loadUsers = async () => {
    setError(null);
    try {
      const res = await api.listUsers();
      setUsers(res.users);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  createEffect(() => {
    void loadUsers();
  });

  const create = async (e: Event) => {
    e.preventDefault();
    setError(null);
    setNotice(null);
    try {
      await api.createUser(username().trim(), password(), role());
      setUsername("");
      setPassword("");
      setNotice("User created in SQLite.");
      await loadUsers();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  const remove = async (name: string) => {
    setError(null);
    setNotice(null);
    try {
      await api.deleteUser(name);
      setNotice(`Deleted user ${name}.`);
      await loadUsers();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    }
  };

  return (
    <div>
      <div class="header-row">
        <h1>Console Users (SQLite)</h1>
        <button class="btn" onClick={() => void loadUsers()}>Refresh</button>
      </div>
      <Show when={error()}>{(e) => <div class="alert alert-error">{e()}</div>}</Show>
      <Show when={notice()}>{(n) => <div class="alert alert-ok">{n()}</div>}</Show>

      <div class="card">
        <h2>Create User</h2>
        <form class="form-grid" onSubmit={(e) => void create(e)}>
          <div class="field">
            <label>Username</label>
            <input class="input" value={username()} onInput={(e) => setUsername(e.currentTarget.value)} required />
          </div>
          <div class="field">
            <label>Password (min 8 chars)</label>
            <input class="input" type="password" value={password()} onInput={(e) => setPassword(e.currentTarget.value)} required minLength={8} />
          </div>
          <div class="field">
            <label>Role</label>
            <select class="select" value={role()} onChange={(e) => setRole(e.currentTarget.value as UserRole)}>
              <option value="user">user (Object Browser)</option>
              <option value="admin">admin (Full Management)</option>
            </select>
          </div>
          <div class="field" style="display: flex; align-items: flex-end;">
            <button class="btn btn-primary" type="submit">Create User</button>
          </div>
        </form>
      </div>

      <div class="card">
        <h2>Users</h2>
        <table class="table">
          <thead>
            <tr>
              <th>Username</th>
              <th>Role</th>
              <th>Status</th>
              <th>Created</th>
              <th />
            </tr>
          </thead>
          <tbody>
            <For each={users()}>
              {(u) => (
                <tr>
                  <td class="mono">{u.username}</td>
                  <td>{u.role}</td>
                  <td>{u.enabled ? "enabled" : "disabled"}</td>
                  <td>{formatTime(u.created_at)}</td>
                  <td>
                    <Show when={u.username !== props.currentUsername}>
                      <button class="btn btn-sm btn-danger" onClick={() => void remove(u.username)}>Delete</button>
                    </Show>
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
