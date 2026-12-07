(() => {
  const state = {
    user: null,
    buckets: [],
    selectedBucket: null,
    prefix: '',
    nextToken: null,
    selectedObject: null,
  };

  const $ = (id) => document.getElementById(id);

  function showToast(message, kind = 'info') {
    const container = $('toast-container');
    const el = document.createElement('div');
    el.className = `toast ${kind === 'error' ? 'toast-error' : kind === 'success' ? 'toast-success' : ''}`;
    el.textContent = message;
    container.appendChild(el);
    setTimeout(() => el.remove(), 4000);
  }

  async function api(path, options = {}) {
    const res = await fetch(`/_soko/api${path}`, {
      credentials: 'same-origin',
      ...options,
      headers: {
        ...(options.body && !(options.body instanceof Blob) && !(options.body instanceof ArrayBuffer)
          ? { 'Content-Type': 'application/json' }
          : {}),
        ...(options.headers || {}),
      },
    });
    if (res.status === 204) return null;
    const ct = res.headers.get('content-type') || '';
    const data = ct.includes('application/json') ? await res.json() : await res.text();
    if (!res.ok) {
      const msg = (data && data.error) || (typeof data === 'string' && data) || `HTTP ${res.status}`;
      const err = new Error(msg);
      err.status = res.status;
      throw err;
    }
    return data;
  }

  function formatBytes(bytes) {
    if (bytes === 0) return '0 B';
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
    const i = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
    return `${(bytes / Math.pow(1024, i)).toFixed(i === 0 ? 0 : 1)} ${units[i]}`;
  }

  function formatTime(ts) {
    if (!ts) return '-';
    try {
      return new Date(ts * 1000).toLocaleString();
    } catch {
      return String(ts);
    }
  }

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function backendBadge(kind) {
    if (kind === 'local_dir') return '<span class="badge badge-local">LocalDir</span>';
    if (kind === 'sftp') return '<span class="badge badge-sftp">SFTP</span>';
    return '<span class="badge badge-native">Native</span>';
  }

  function flagBadges(b) {
    let out = '';
    if (b.read_only) out += '<span class="badge badge-ro">RO</span>';
    if (b.public_read) out += '<span class="badge badge-public">Public</span>';
    return out;
  }

  function switchTab(tab) {
    document.querySelectorAll('.nav-item').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.tab === tab);
    });
    document.querySelectorAll('.tab-panel').forEach((panel) => {
      panel.classList.toggle('hidden', panel.id !== `tab-${tab}`);
      panel.classList.toggle('active', panel.id === `tab-${tab}`);
    });
    if (tab === 'browser' || tab === 'buckets') loadBuckets();
    if (tab === 'keys' && state.user?.role === 'admin') loadKeys();
    if (tab === 'users' && state.user?.role === 'admin') loadUsers();
  }

  function applyRoleVisibility() {
    const isAdmin = state.user?.role === 'admin';
    document.querySelectorAll('.admin-only').forEach((el) => {
      el.classList.toggle('hidden', !isAdmin);
    });
    $('current-username').textContent = state.user?.username || '';
    $('current-role').textContent = state.user?.role || '';
    $('user-avatar').textContent = (state.user?.username || '?').slice(0, 1).toUpperCase();
  }

  async function initAuth() {
    try {
      const status = await api('/auth/status');
      $('auth-error').classList.add('hidden');
      if (status.authenticated && status.user) {
        state.user = status.user;
        $('auth-view').classList.add('hidden');
        $('app-shell').classList.remove('hidden');
        applyRoleVisibility();
        await loadBuckets();
      } else {
        state.user = null;
        $('app-shell').classList.add('hidden');
        $('auth-view').classList.remove('hidden');
        if (!status.initialized) {
          $('setup-form').classList.remove('hidden');
          $('login-form').classList.add('hidden');
        } else {
          $('setup-form').classList.add('hidden');
          $('login-form').classList.remove('hidden');
        }
      }
    } catch (err) {
      $('auth-view').classList.remove('hidden');
      $('auth-error').textContent = err.message;
      $('auth-error').classList.remove('hidden');
    }
  }

  async function loadBuckets() {
    try {
      const [bucketsResp, mountsResp] = await Promise.all([
        api('/buckets'),
        state.user?.role === 'admin' ? api('/mounts').catch(() => ({ mounts: [] })) : Promise.resolve({ mounts: [] }),
      ]);
      state.buckets = bucketsResp.buckets || [];
      const mountMap = new Map((mountsResp.mounts || []).map((m) => [m.bucket, m]));
      renderBrowserBucketList();
      renderBucketsTable(mountMap);
    } catch (err) {
      if (err.status === 401) return initAuth();
      showToast(err.message, 'error');
    }
  }

  function renderBrowserBucketList() {
    const list = $('browser-bucket-list');
    if (state.buckets.length === 0) {
      list.innerHTML = '<div class="muted">No buckets yet.</div>';
      return;
    }
    list.innerHTML = state.buckets
      .map(
        (b) => `
      <button class="bucket-item ${state.selectedBucket?.name === b.name ? 'active' : ''}" data-bucket="${escapeHtml(b.name)}">
        <div class="bucket-item-name">${escapeHtml(b.name)}</div>
        <div>${backendBadge(b.kind)}${flagBadges(b)}</div>
      </button>
    `
      )
      .join('');
    list.querySelectorAll('.bucket-item').forEach((btn) => {
      btn.addEventListener('click', () => {
        const found = state.buckets.find((b) => b.name === btn.dataset.bucket);
        if (found) selectBucket(found);
      });
    });
  }

  function selectBucket(bucket) {
    state.selectedBucket = bucket;
    state.prefix = '';
    state.nextToken = null;
    state.selectedObject = null;
    $('prefix-search').value = '';
    $('browser-empty-state').classList.add('hidden');
    $('browser-active-pane').classList.remove('hidden');
    $('inspector-drawer').classList.add('hidden');
    $('upload-label').classList.toggle('hidden', !!bucket.read_only);
    $('dropzone').classList.toggle('hidden', !!bucket.read_only);
    renderBrowserBucketList();
    loadObjects(false);
  }

  function renderBreadcrumbs() {
    const el = $('breadcrumbs');
    if (!state.selectedBucket) {
      el.innerHTML = '';
      return;
    }
    const parts = state.prefix ? state.prefix.split('/').filter(Boolean) : [];
    let html = `<button class="crumb-btn" data-prefix="">${escapeHtml(state.selectedBucket.name)}</button>`;
    let acc = '';
    for (const part of parts) {
      acc += `${part}/`;
      html += `<span>/</span><button class="crumb-btn" data-prefix="${escapeHtml(acc)}">${escapeHtml(part)}</button>`;
    }
    el.innerHTML = html;
    el.querySelectorAll('.crumb-btn').forEach((btn) => {
      btn.addEventListener('click', () => {
        state.prefix = btn.dataset.prefix;
        $('prefix-search').value = state.prefix;
        loadObjects(false);
      });
    });
  }

  async function loadObjects(append = false) {
    if (!state.selectedBucket) return;
    renderBreadcrumbs();
    const params = new URLSearchParams();
    if (state.prefix) params.set('prefix', state.prefix);
    params.set('delimiter', '/');
    if (append && state.nextToken) params.set('continuation_token', state.nextToken);

    try {
      const data = await api(`/buckets/${encodeURIComponent(state.selectedBucket.name)}/objects?${params}`);
      state.nextToken = data.next_continuation_token || null;
      $('pagination-bar').classList.toggle('hidden', !data.is_truncated);
      const tbody = $('object-table-body');
      if (!append) tbody.innerHTML = '';

      for (const cp of data.common_prefixes || []) {
        const label = cp.slice(state.prefix.length);
        const tr = document.createElement('tr');
        tr.innerHTML = `
          <td><button class="obj-link folder-link" data-folder="${escapeHtml(cp)}">${escapeHtml(label)}</button></td>
          <td>-</td>
          <td>-</td>
          <td class="col-actions"></td>
        `;
        tr.querySelector('.folder-link').addEventListener('click', () => {
          state.prefix = cp;
          $('prefix-search').value = cp;
          loadObjects(false);
        });
        tbody.appendChild(tr);
      }

      for (const obj of data.objects || []) {
        const label = obj.key.startsWith(state.prefix) ? obj.key.slice(state.prefix.length) : obj.key;
        const objUrl = `/_soko/api/buckets/${encodeURIComponent(state.selectedBucket.name)}/object?key=${encodeURIComponent(obj.key)}`;
        const tr = document.createElement('tr');
        tr.innerHTML = `
          <td><button class="obj-link" data-key="${escapeHtml(obj.key)}">${escapeHtml(label || obj.key)}</button></td>
          <td>${formatBytes(obj.size)}</td>
          <td>${formatTime(obj.last_modified)}</td>
          <td class="col-actions">
            <a class="btn btn-secondary btn-sm" href="${objUrl}" download>Download</a>
            ${!state.selectedBucket.read_only ? `<button class="btn btn-danger btn-sm del-obj-btn">Delete</button>` : ''}
          </td>
        `;
        tr.querySelector('.obj-link').addEventListener('click', () => inspectObject(obj));
        const delBtn = tr.querySelector('.del-obj-btn');
        if (delBtn) {
          delBtn.addEventListener('click', () => deleteObject(obj.key));
        }
        tbody.appendChild(tr);
      }

      if (!append && tbody.children.length === 0) {
        tbody.innerHTML = '<tr><td colspan="4" class="empty-state">No objects found under this prefix.</td></tr>';
      }
    } catch (err) {
      showToast(err.message, 'error');
    }
  }

  async function inspectObject(obj) {
    state.selectedObject = obj;
    const bucket = state.selectedBucket;
    const objUrl = `/_soko/api/buckets/${encodeURIComponent(bucket.name)}/object?key=${encodeURIComponent(obj.key)}`;
    $('inspector-drawer').classList.remove('hidden');
    $('inspector-title').textContent = obj.key;
    $('inspector-download-link').href = objUrl;
    $('inspector-delete-btn').classList.toggle('hidden', !!bucket.read_only);
    $('inspector-meta').innerHTML = `
      <div class="meta-label">Size</div><div class="meta-val">${formatBytes(obj.size)} (${obj.size} B)</div>
      <div class="meta-label">ETag</div><div class="meta-val">${escapeHtml(obj.etag)}</div>
      <div class="meta-label">Content-Type</div><div class="meta-val">${escapeHtml(obj.content_type || 'application/octet-stream')}</div>
      <div class="meta-label">Modified</div><div class="meta-val">${formatTime(obj.last_modified)}</div>
    `;

    const preview = $('inspector-preview');
    const ct = (obj.content_type || '').toLowerCase();
    if (ct.startsWith('image/')) {
      preview.innerHTML = `<img src="${objUrl}" alt="${escapeHtml(obj.key)}">`;
    } else if (ct === 'application/pdf') {
      preview.innerHTML = `<iframe src="${objUrl}" title="PDF Preview"></iframe>`;
    } else if (ct.startsWith('text/') || ct.includes('json') || ct.includes('xml') || ct.includes('yaml') || ct.includes('toml')) {
      preview.textContent = 'Loading preview...';
      try {
        const res = await fetch(objUrl, { credentials: 'same-origin' });
        const txt = await res.text();
        const pre = document.createElement('pre');
        pre.textContent = txt.slice(0, 65536);
        preview.innerHTML = '';
        preview.appendChild(pre);
      } catch (err) {
        preview.textContent = `Preview failed: ${err.message}`;
      }
    } else {
      preview.innerHTML = '<div class="muted">Binary object — click Download to inspect locally.</div>';
    }
  }

  async function uploadFiles(files) {
    if (!state.selectedBucket || state.selectedBucket.read_only) return;
    for (const file of files) {
      const key = `${state.prefix}${file.name}`;
      try {
        await api(
          `/buckets/${encodeURIComponent(state.selectedBucket.name)}/object?key=${encodeURIComponent(key)}`,
          {
            method: 'PUT',
            body: file,
            headers: { 'Content-Type': file.type || 'application/octet-stream' },
          }
        );
        showToast(`Uploaded ${key}`, 'success');
      } catch (err) {
        showToast(`Upload failed (${key}): ${err.message}`, 'error');
      }
    }
    loadObjects(false);
  }

  async function deleteObject(key) {
    if (!state.selectedBucket) return;
    if (!confirm(`Delete object "${key}"?`)) return;
    try {
      await api(
        `/buckets/${encodeURIComponent(state.selectedBucket.name)}/object?key=${encodeURIComponent(key)}`,
        { method: 'DELETE' }
      );
      showToast(`Deleted ${key}`, 'success');
      if (state.selectedObject?.key === key) {
        $('inspector-drawer').classList.add('hidden');
        state.selectedObject = null;
      }
      loadObjects(false);
    } catch (err) {
      showToast(err.message, 'error');
    }
  }

  function describeMount(mount) {
    if (!mount || !mount.config) return 'Native Soko Storage';
    const cfg = mount.config;
    if (cfg.kind === 'local_dir') return cfg.root_path;
    if (cfg.kind === 'sftp') {
      const authDesc = cfg.auth?.type === 'password_env'
        ? `env:${cfg.auth.env_var}`
        : cfg.auth?.type === 'private_key_env'
          ? `key-env:${cfg.auth.env_var}`
          : cfg.auth?.type === 'private_key'
            ? `key:${cfg.auth.private_key_path}`
            : 'redacted';
      return `${cfg.username}@${cfg.host}:${cfg.port}${cfg.remote_root} (${authDesc})`;
    }
    return '-';
  }

  function renderBucketsTable(mountMap) {
    const tbody = $('buckets-table-body');
    if (state.buckets.length === 0) {
      tbody.innerHTML = '<tr><td colspan="5" class="empty-state">No buckets configured.</td></tr>';
      return;
    }
    tbody.innerHTML = '';
    for (const b of state.buckets) {
      const mount = mountMap.get(b.name);
      const isMount = b.kind !== 'native';
      const isAdmin = state.user?.role === 'admin';
      const tr = document.createElement('tr');
      tr.innerHTML = `
        <td><strong>${escapeHtml(b.name)}</strong></td>
        <td>${backendBadge(b.kind)}</td>
        <td>${flagBadges(b) || '<span class="muted">-</span>'}</td>
        <td><code>${escapeHtml(describeMount(mount))}</code></td>
        <td class="col-actions">
          <button class="btn btn-secondary btn-sm browse-btn">Browse</button>
          ${isMount && isAdmin ? '<button class="btn btn-secondary btn-sm test-btn">Test Connection</button>' : ''}
          ${(!isMount || isAdmin) ? '<button class="btn btn-danger btn-sm remove-btn">Remove</button>' : ''}
        </td>
      `;
      tr.querySelector('.browse-btn').addEventListener('click', () => {
        switchTab('browser');
        selectBucket(b);
      });
      const testBtn = tr.querySelector('.test-btn');
      if (testBtn) {
        testBtn.addEventListener('click', async () => {
          try {
            await api(`/mounts/${encodeURIComponent(b.name)}/test`, { method: 'POST' });
            showToast(`Connection to "${b.name}" succeeded`, 'success');
          } catch (err) {
            showToast(`Connection failed: ${err.message}`, 'error');
          }
        });
      }
      const removeBtn = tr.querySelector('.remove-btn');
      if (removeBtn) {
        removeBtn.addEventListener('click', async () => {
          if (!confirm(`Remove ${isMount ? 'mount' : 'bucket'} "${b.name}"?`)) return;
          try {
            if (isMount) {
              await api(`/mounts/${encodeURIComponent(b.name)}`, { method: 'DELETE' });
            } else {
              await api(`/buckets/${encodeURIComponent(b.name)}`, { method: 'DELETE' });
            }
            showToast(`Removed "${b.name}"`, 'success');
            if (state.selectedBucket?.name === b.name) {
              state.selectedBucket = null;
              $('browser-active-pane').classList.add('hidden');
              $('browser-empty-state').classList.remove('hidden');
            }
            loadBuckets();
          } catch (err) {
            showToast(err.message, 'error');
          }
        });
      }
      tbody.appendChild(tr);
    }
  }

  async function loadKeys() {
    try {
      const data = await api('/keys');
      const tbody = $('keys-table-body');
      const keys = data.keys || [];
      if (keys.length === 0) {
        tbody.innerHTML = '<tr><td colspan="6" class="empty-state">No access keys generated yet.</td></tr>';
        return;
      }
      tbody.innerHTML = '';
      for (const k of keys) {
        const caps = Object.entries(k.caps || {})
          .filter(([, v]) => v)
          .map(([name]) => name.replace('can_', ''))
          .join(', ');
        const scope = Array.isArray(k.scope) ? k.scope.join(', ') : k.scope;
        const tr = document.createElement('tr');
        tr.innerHTML = `
          <td><code>${escapeHtml(k.access_key_id)}</code></td>
          <td>${escapeHtml(k.description || '-')}</td>
          <td>${escapeHtml(caps || 'none')}</td>
          <td><code>${escapeHtml(scope)}</code></td>
          <td>${k.enabled ? '<span class="badge badge-ok">Enabled</span>' : '<span class="badge badge-off">Disabled</span>'}</td>
          <td class="col-actions">
            <button class="btn btn-secondary btn-sm toggle-key-btn">${k.enabled ? 'Disable' : 'Enable'}</button>
            <button class="btn btn-danger btn-sm del-key-btn">Delete</button>
          </td>
        `;
        tr.querySelector('.toggle-key-btn').addEventListener('click', async () => {
          try {
            await api(`/keys/${encodeURIComponent(k.access_key_id)}`, {
              method: 'PATCH',
              body: JSON.stringify({ enabled: !k.enabled }),
            });
            loadKeys();
          } catch (err) {
            showToast(err.message, 'error');
          }
        });
        tr.querySelector('.del-key-btn').addEventListener('click', async () => {
          if (!confirm(`Delete access key "${k.access_key_id}"?`)) return;
          try {
            await api(`/keys/${encodeURIComponent(k.access_key_id)}`, { method: 'DELETE' });
            showToast(`Deleted key ${k.access_key_id}`, 'success');
            loadKeys();
          } catch (err) {
            showToast(err.message, 'error');
          }
        });
        tbody.appendChild(tr);
      }
    } catch (err) {
      showToast(err.message, 'error');
    }
  }

  async function loadUsers() {
    try {
      const data = await api('/users');
      const tbody = $('users-table-body');
      const users = data.users || [];
      tbody.innerHTML = '';
      for (const u of users) {
        const tr = document.createElement('tr');
        tr.innerHTML = `
          <td><strong>${escapeHtml(u.username)}</strong></td>
          <td><span class="badge ${u.role === 'admin' ? 'badge-sftp' : 'badge-native'}">${escapeHtml(u.role)}</span></td>
          <td>${u.enabled ? '<span class="badge badge-ok">Enabled</span>' : '<span class="badge badge-off">Disabled</span>'}</td>
          <td class="col-actions">
            <button class="btn btn-secondary btn-sm passwd-btn">Change Password</button>
            <button class="btn btn-danger btn-sm del-user-btn">Delete</button>
          </td>
        `;
        tr.querySelector('.passwd-btn').addEventListener('click', async () => {
          const password = prompt(`New password for "${u.username}":`);
          if (!password) return;
          try {
            await api(`/users/${encodeURIComponent(u.username)}/password`, {
              method: 'PATCH',
              body: JSON.stringify({ password }),
            });
            showToast(`Password updated for ${u.username}`, 'success');
          } catch (err) {
            showToast(err.message, 'error');
          }
        });
        tr.querySelector('.del-user-btn').addEventListener('click', async () => {
          if (!confirm(`Delete user "${u.username}"?`)) return;
          try {
            await api(`/users/${encodeURIComponent(u.username)}`, { method: 'DELETE' });
            showToast(`Deleted user ${u.username}`, 'success');
            loadUsers();
          } catch (err) {
            showToast(err.message, 'error');
          }
        });
        tbody.appendChild(tr);
      }
    } catch (err) {
      showToast(err.message, 'error');
    }
  }

  function updateSftpAuthFields() {
    const mode = $('sftp-auth-mode').value;
    document.querySelectorAll('.sftp-auth-field').forEach((el) => {
      const modes = (el.dataset.mode || '').split(' ');
      el.classList.toggle('hidden', !modes.includes(mode));
    });
  }

  function bindEvents() {
    document.querySelectorAll('.nav-item').forEach((btn) => {
      btn.addEventListener('click', () => switchTab(btn.dataset.tab));
    });

    $('setup-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      $('auth-error').classList.add('hidden');
      try {
        await api('/auth/setup', {
          method: 'POST',
          body: JSON.stringify({
            username: $('setup-username').value.trim(),
            password: $('setup-password').value,
          }),
        });
        $('setup-password').value = '';
        await initAuth();
      } catch (err) {
        $('auth-error').textContent = err.message;
        $('auth-error').classList.remove('hidden');
      }
    });

    $('login-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      $('auth-error').classList.add('hidden');
      try {
        await api('/auth/login', {
          method: 'POST',
          body: JSON.stringify({
            username: $('login-username').value.trim(),
            password: $('login-password').value,
          }),
        });
        $('login-password').value = '';
        await initAuth();
      } catch (err) {
        $('auth-error').textContent = err.message;
        $('auth-error').classList.remove('hidden');
      }
    });

    $('logout-btn').addEventListener('click', async () => {
      await api('/auth/logout', { method: 'POST' }).catch(() => {});
      await initAuth();
    });

    $('browser-refresh-btn').addEventListener('click', () => {
      loadBuckets();
      if (state.selectedBucket) loadObjects(false);
    });
    $('buckets-refresh-btn').addEventListener('click', loadBuckets);
    $('keys-refresh-btn').addEventListener('click', loadKeys);
    $('users-refresh-btn').addEventListener('click', loadUsers);

    $('prefix-search-btn').addEventListener('click', () => {
      state.prefix = $('prefix-search').value;
      loadObjects(false);
    });
    $('prefix-search').addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        state.prefix = $('prefix-search').value;
        loadObjects(false);
      }
    });
    $('load-more-btn').addEventListener('click', () => loadObjects(true));
    $('inspector-close-btn').addEventListener('click', () => {
      $('inspector-drawer').classList.add('hidden');
    });
    $('inspector-delete-btn').addEventListener('click', () => {
      if (state.selectedObject) deleteObject(state.selectedObject.key);
    });

    $('file-upload-input').addEventListener('change', (e) => {
      if (e.target.files?.length) uploadFiles(e.target.files);
      e.target.value = '';
    });

    const dz = $('dropzone');
    dz.addEventListener('dragover', (e) => {
      e.preventDefault();
      dz.classList.add('drag-over');
    });
    dz.addEventListener('dragleave', () => dz.classList.remove('drag-over'));
    dz.addEventListener('drop', (e) => {
      e.preventDefault();
      dz.classList.remove('drag-over');
      if (e.dataTransfer?.files?.length) uploadFiles(e.dataTransfer.files);
    });

    $('create-bucket-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        await api('/buckets', {
          method: 'POST',
          body: JSON.stringify({
            name: $('new-bucket-name').value.trim(),
            public_read: $('new-bucket-public').checked,
          }),
        });
        $('new-bucket-name').value = '';
        showToast('Native bucket created', 'success');
        loadBuckets();
      } catch (err) {
        showToast(err.message, 'error');
      }
    });

    $('mount-local-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        await api('/mounts', {
          method: 'POST',
          body: JSON.stringify({
            bucket: $('local-bucket').value.trim(),
            public_read: $('local-public-read').checked,
            config: {
              kind: 'local_dir',
              root_path: $('local-root-path').value.trim(),
              read_only: $('local-read-only').checked,
            },
          }),
        });
        $('local-bucket').value = '';
        $('local-root-path').value = '';
        showToast('Local directory mounted', 'success');
        loadBuckets();
      } catch (err) {
        showToast(err.message, 'error');
      }
    });

    $('sftp-auth-mode').addEventListener('change', updateSftpAuthFields);
    $('sftp-host-key-mode').addEventListener('change', () => {
      $('sftp-fingerprint-wrap').classList.toggle('hidden', $('sftp-host-key-mode').value !== 'strict');
    });

    $('mount-sftp-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const mode = $('sftp-auth-mode').value;
      const passphraseEnv = $('sftp-passphrase-env').value.trim() || null;
      let auth;
      if (mode === 'password_env') {
        auth = { type: 'password_env', env_var: $('sftp-password-env').value.trim() };
      } else if (mode === 'password') {
        auth = { type: 'password', password: $('sftp-password-inline').value };
      } else if (mode === 'private_key') {
        auth = {
          type: 'private_key',
          private_key_path: $('sftp-key-path').value.trim(),
          passphrase_env: passphraseEnv,
        };
      } else {
        auth = {
          type: 'private_key_env',
          env_var: $('sftp-key-env').value.trim(),
          passphrase_env: passphraseEnv,
        };
      }
      const hostKeyPolicy =
        $('sftp-host-key-mode').value === 'strict'
          ? { mode: 'strict', sha256_fingerprint: $('sftp-fingerprint').value.trim() }
          : { mode: 'accept_any' };

      try {
        await api('/mounts', {
          method: 'POST',
          body: JSON.stringify({
            bucket: $('sftp-bucket').value.trim(),
            public_read: $('sftp-public-read').checked,
            config: {
              kind: 'sftp',
              host: $('sftp-host').value.trim(),
              port: Number($('sftp-port').value) || 22,
              username: $('sftp-username').value.trim(),
              auth,
              remote_root: $('sftp-remote-root').value.trim() || '/',
              read_only: $('sftp-read-only').checked,
              host_key_policy: hostKeyPolicy,
            },
          }),
        });
        $('sftp-bucket').value = '';
        $('sftp-password-inline').value = '';
        showToast('SFTP mount created', 'success');
        loadBuckets();
      } catch (err) {
        showToast(err.message, 'error');
      }
    });

    $('create-key-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      const rawBuckets = $('key-buckets').value.trim();
      const scope =
        !rawBuckets || rawBuckets === '*'
          ? '*'
          : rawBuckets
              .split(',')
              .map((s) => s.trim())
              .filter(Boolean);
      try {
        const created = await api('/keys', {
          method: 'POST',
          body: JSON.stringify({
            description: $('key-description').value.trim(),
            caps: {
              can_read: $('cap-read').checked,
              can_write: $('cap-write').checked,
              can_delete: $('cap-delete').checked,
              can_list: $('cap-list').checked,
              can_admin: $('cap-admin').checked,
            },
            scope,
          }),
        });
        $('key-description').value = '';
        $('created-access-key-id').textContent = created.access_key_id;
        $('created-secret-key').textContent = created.secret_access_key;
        const origin = window.location.origin;
        $('created-key-snippet').textContent = [
          `export AWS_ACCESS_KEY_ID="${created.access_key_id}"`,
          `export AWS_SECRET_ACCESS_KEY="${created.secret_access_key}"`,
          `soko-client --endpoint "${origin}" ls`,
          `aws --endpoint-url "${origin}" s3 ls`,
        ].join('\n');
        $('created-key-banner').classList.remove('hidden');
        showToast('Access key generated', 'success');
        loadKeys();
      } catch (err) {
        showToast(err.message, 'error');
      }
    });

    $('dismiss-key-banner').addEventListener('click', () => {
      $('created-key-banner').classList.add('hidden');
    });

    document.querySelectorAll('.copy-btn').forEach((btn) => {
      btn.addEventListener('click', async () => {
        const text = $(btn.dataset.copyTarget)?.textContent || '';
        try {
          await navigator.clipboard.writeText(text);
          showToast('Copied to clipboard', 'success');
        } catch {
          showToast('Copy failed', 'error');
        }
      });
    });

    $('create-user-form').addEventListener('submit', async (e) => {
      e.preventDefault();
      try {
        await api('/users', {
          method: 'POST',
          body: JSON.stringify({
            username: $('new-user-name').value.trim(),
            password: $('new-user-password').value,
            role: $('new-user-role').value,
          }),
        });
        $('new-user-name').value = '';
        $('new-user-password').value = '';
        showToast('User created', 'success');
        loadUsers();
      } catch (err) {
        showToast(err.message, 'error');
      }
    });
  }

  updateSftpAuthFields();
  bindEvents();
  initAuth();
})();
