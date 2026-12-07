import { Show, createEffect, createSignal } from "solid-js";
import { api, type AuthStatus } from "./api";
import AuthView from "./components/AuthView";
import Sidebar, { type NavTab } from "./components/Sidebar";
import ObjectBrowser from "./components/ObjectBrowser";
import BucketsMounts from "./components/BucketsMounts";
import AccessKeys from "./components/AccessKeys";
import UsersPanel from "./components/UsersPanel";

export default function App() {
  const [status, setStatus] = createSignal<AuthStatus | null>(null);
  const [loadError, setLoadError] = createSignal<string | null>(null);
  const [tab, setTab] = createSignal<NavTab>("browser");
  const [selectedBucket, setSelectedBucket] = createSignal<string | null>(null);

  const refreshAuth = async () => {
    setLoadError(null);
    try {
      setStatus(await api.authStatus());
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : String(err));
    }
  };

  createEffect(() => {
    void refreshAuth();
  });

  const handleLogout = async () => {
    try {
      await api.authLogout();
    } finally {
      setSelectedBucket(null);
      await refreshAuth();
    }
  };

  const openBucket = (bucket: string) => {
    setSelectedBucket(bucket);
    setTab("browser");
  };

  return (
    <Show
      when={status()}
      fallback={
        <div class="auth-wrap">
          <div class="card auth-card">
            <h1>Soko Console</h1>
            <Show when={loadError()} fallback={<p style="color: var(--muted)">Connecting to Soko admin API...</p>}>
              {(err) => (
                <>
                  <div class="alert alert-error">{err()}</div>
                  <button class="btn btn-primary" onClick={() => void refreshAuth()}>
                    Retry
                  </button>
                </>
              )}
            </Show>
          </div>
        </div>
      }
    >
      {(auth) => (
        <Show
          when={auth().authenticated && auth().user}
          fallback={<AuthView initialized={auth().initialized} onSuccess={() => void refreshAuth()} />}
        >
          {(user) => (
            <div class="layout">
              <Sidebar
                user={user()}
                activeTab={tab()}
                onSelectTab={(next) => setTab(next)}
                onLogout={() => void handleLogout()}
              />
              <main class="main">
                <Show when={tab() === "browser"}>
                  <ObjectBrowser
                    selectedBucket={selectedBucket()}
                    onSelectBucket={setSelectedBucket}
                  />
                </Show>
                <Show when={tab() === "mounts"}>
                  <BucketsMounts isAdmin={user().role === "admin"} onOpenBucket={openBucket} />
                </Show>
                <Show when={tab() === "keys" && user().role === "admin"}>
                  <AccessKeys />
                </Show>
                <Show when={tab() === "users" && user().role === "admin"}>
                  <UsersPanel currentUsername={user().username} />
                </Show>
              </main>
            </div>
          )}
        </Show>
      )}
    </Show>
  );
}
