import type { FileEntry, FileRootsResponse, PowerInfoResponse, ServerInfo, SystemMetrics } from '../types';

const TOKEN_KEY = 'remotec_auth_token';

export function getSavedToken(): string | null {
  try {
    return localStorage.getItem(TOKEN_KEY);
  } catch {
    return null;
  }
}

export function saveToken(token: string | null): void {
  try {
    if (token) {
      localStorage.setItem(TOKEN_KEY, token);
    } else {
      localStorage.removeItem(TOKEN_KEY);
    }
  } catch {
    // Ignore storage errors in private browsing
  }
}

async function apiFetch<T>(
  path: string,
  options: RequestInit = {},
  token?: string | null
): Promise<T> {
  const headers = new Headers(options.headers || {});
  const authToken = token ?? getSavedToken();
  if (authToken) {
    headers.set('Authorization', `Bearer ${authToken}`);
  }
  if (options.body && !(options.body instanceof FormData) && !headers.has('Content-Type')) {
    headers.set('Content-Type', 'application/json');
  }

  const res = await fetch(path, { ...options, headers });
  if (!res.ok) {
    let msg = `请求失败 (${res.status})`;
    try {
      const data = await res.json();
      if (data?.detail) msg = String(data.detail);
    } catch {
      // Ignore parse error
    }
    const err = new Error(msg) as Error & { status?: number };
    err.status = res.status;
    throw err;
  }
  return res.json() as Promise<T>;
}

export const api = {
  health: () =>
    apiFetch<{ ok: boolean; device_name: string; version: string }>('/api/health', {}, null),

  login: (pin: string) =>
    apiFetch<{ ok: boolean; token: string; device_name: string }>(
      '/api/auth/login',
      { method: 'POST', body: JSON.stringify({ pin }) },
      null
    ),

  verify: (token: string) =>
    apiFetch<{ ok: boolean; device_name: string }>('/api/auth/verify', {}, token),

  getInfo: () => apiFetch<ServerInfo>('/api/info'),

  getSystemStatus: () => apiFetch<SystemMetrics>('/api/system/status'),

  setVolume: (payload: { level?: number; muted?: boolean }) =>
    apiFetch<{ available: boolean; level: number; muted: boolean }>('/api/system/volume', {
      method: 'POST',
      body: JSON.stringify(payload),
    }),

  sendMedia: (action: string) =>
    apiFetch<{ ok: boolean }>('/api/system/media', {
      method: 'POST',
      body: JSON.stringify({ action }),
    }),

  sendPower: (action: string) =>
    apiFetch<{ ok: boolean; message: string }>('/api/system/power', {
      method: 'POST',
      body: JSON.stringify({ action }),
    }),

  getPowerInfo: () => apiFetch<PowerInfoResponse>('/api/system/power-info'),

  setKeepAwake: (enabled: boolean) =>
    apiFetch<{ ok: boolean; keep_awake: boolean; message: string }>('/api/system/keep-awake', {
      method: 'POST',
      body: JSON.stringify({ enabled }),
    }),

  wakeScreen: () =>
    apiFetch<{ ok: boolean; message: string }>('/api/system/wake-screen', {
      method: 'POST',
    }),

  unlockWindows: (windows_pin: string) =>
    apiFetch<{ ok: boolean; message: string }>('/api/system/unlock', {
      method: 'POST',
      body: JSON.stringify({ windows_pin }),
    }),

  sendWol: (mac: string, broadcast_ip = '255.255.255.255') =>
    apiFetch<{ ok: boolean; message: string }>('/api/system/wol', {
      method: 'POST',
      body: JSON.stringify({ mac, broadcast_ip }),
    }),

  listCameras: () =>
    apiFetch<{ devices: { name: string; is_default: boolean }[] }>('/api/camera/list'),

  openCameraApp: () =>
    apiFetch<{ ok: boolean; message: string }>('/api/camera/open-app', {
      method: 'POST',
    }),

  getClipboard: () => apiFetch<{ text: string }>('/api/clipboard'),

  setClipboard: (text: string, auto_paste = false) =>
    apiFetch<{ ok: boolean }>('/api/clipboard', {
      method: 'POST',
      body: JSON.stringify({ text, auto_paste }),
    }),

  changePin: (new_pin: string) =>
    apiFetch<{ ok: boolean }>('/api/settings/pin', {
      method: 'POST',
      body: JSON.stringify({ new_pin }),
    }),

  listFileRoots: () => apiFetch<FileRootsResponse>('/api/files/roots'),

  listFiles: (path: string) =>
    apiFetch<{ path: string; parent: string | null; items: FileEntry[] }>(
      `/api/files/list?path=${encodeURIComponent(path)}`
    ),

  getDownloadUrl: (path: string) => {
    const tok = getSavedToken() || '';
    return `/api/files/download?path=${encodeURIComponent(path)}&token=${encodeURIComponent(tok)}`;
  },

  uploadFiles: (directory: string, files: FileList | File[]) => {
    const fd = new FormData();
    fd.append('directory', directory);
    Array.from(files).forEach((f) => fd.append('files', f, f.name));
    return apiFetch<{ ok: boolean; saved: string[]; directory: string }>('/api/files/upload', {
      method: 'POST',
      body: fd,
    });
  },

  mkdir: (parent: string, name: string) =>
    apiFetch<{ ok: boolean; path: string }>('/api/files/mkdir', {
      method: 'POST',
      body: JSON.stringify({ parent, name }),
    }),

  renameFile: (path: string, new_name: string) =>
    apiFetch<{ ok: boolean; path: string }>('/api/files/rename', {
      method: 'POST',
      body: JSON.stringify({ path, new_name }),
    }),

  deleteFile: (path: string) =>
    apiFetch<{ ok: boolean }>(`/api/files/delete?path=${encodeURIComponent(path)}`, {
      method: 'DELETE',
    }),
};
