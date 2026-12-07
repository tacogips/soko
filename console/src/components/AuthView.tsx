import { Show, createSignal } from "solid-js";
import { api } from "../api";

interface Props {
  initialized: boolean;
  onSuccess: () => void;
}

export default function AuthView(props: Props) {
  const [username, setUsername] = createSignal(props.initialized ? "" : "admin");
  const [password, setPassword] = createSignal("");
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);

  const submit = async (e: Event) => {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      if (props.initialized) {
        await api.authLogin(username().trim(), password());
      } else {
        await api.authSetup(username().trim(), password());
      }
      props.onSuccess();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div class="auth-wrap">
      <form class="card auth-card" onSubmit={(e) => void submit(e)}>
        <div class="brand" style="padding: 0 0 14px; margin-bottom: 16px;">
          <span class="brand-dot" />
          <span>SOKO CONSOLE</span>
        </div>
        <h2>{props.initialized ? "Sign in" : "Initial Admin Setup"}</h2>
        <p style="color: var(--muted); margin-top: 0;">
          {props.initialized
            ? "Authenticate with your SQLite-backed Soko account."
            : "Create the first administrator account stored in SQLite."}
        </p>
        <Show when={error()}>
          {(err) => <div class="alert alert-error">{err()}</div>}
        </Show>
        <div class="field" style="margin-bottom: 12px;">
          <label>Username</label>
          <input
            class="input"
            type="text"
            value={username()}
            onInput={(e) => setUsername(e.currentTarget.value)}
            required
            autocomplete="username"
          />
        </div>
        <div class="field" style="margin-bottom: 16px;">
          <label>Password</label>
          <input
            class="input"
            type="password"
            value={password()}
            onInput={(e) => setPassword(e.currentTarget.value)}
            required
            minLength={props.initialized ? 1 : 8}
            autocomplete={props.initialized ? "current-password" : "new-password"}
          />
        </div>
        <button class="btn btn-primary" style="width: 100%;" type="submit" disabled={busy()}>
          {busy() ? "Working..." : props.initialized ? "Sign In" : "Create Admin Account"}
        </button>
      </form>
    </div>
  );
}
