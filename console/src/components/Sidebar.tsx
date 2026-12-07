import { Show } from "solid-js";
import type { UserSummary } from "../api";

export type NavTab = "browser" | "mounts" | "keys" | "users";

interface Props {
  user: UserSummary;
  activeTab: NavTab;
  onSelectTab: (tab: NavTab) => void;
  onLogout: () => void;
}

export default function Sidebar(props: Props) {
  return (
    <aside class="sidebar">
      <div class="brand">
        <span class="brand-dot" />
        <span>SOKO CONSOLE</span>
      </div>
      <nav>
        <button
          class={`nav-item ${props.activeTab === "browser" ? "active" : ""}`}
          onClick={() => props.onSelectTab("browser")}
        >
          Object Browser
        </button>
        <button
          class={`nav-item ${props.activeTab === "mounts" ? "active" : ""}`}
          onClick={() => props.onSelectTab("mounts")}
        >
          Buckets &amp; Mounts
        </button>
        <Show when={props.user.role === "admin"}>
          <button
            class={`nav-item ${props.activeTab === "keys" ? "active" : ""}`}
            onClick={() => props.onSelectTab("keys")}
          >
            Access Keys
          </button>
          <button
            class={`nav-item ${props.activeTab === "users" ? "active" : ""}`}
            onClick={() => props.onSelectTab("users")}
          >
            Users
          </button>
        </Show>
      </nav>
      <div class="sidebar-footer">
        <div style="font-size: 12px; color: var(--muted);">
          Signed in as <strong style="color: var(--text);">{props.user.username}</strong> ({props.user.role})
        </div>
        <button class="btn btn-sm" onClick={() => props.onLogout()}>
          Sign Out
        </button>
      </div>
    </aside>
  );
}
