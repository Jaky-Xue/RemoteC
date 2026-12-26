export interface MonitorInfo {
  index: number;
  name: string;
  left: number;
  top: number;
  width: number;
  height: number;
}

export interface StreamSettings {
  monitor: number;
  fps: number;
  quality: number;
  max_width: number; // 0 = native 1:1 resolution
}

export interface ServerInfo {
  device_name: string;
  lan_urls: string[];
  public_url: string;
  qr_data_url: string;
  public_qr_data_url?: string | null;
  monitors: MonitorInfo[];
  audio: {
    enabled: boolean;
    available: boolean;
    device_name?: string | null;
    sample_rate?: number | null;
    channels?: number | null;
    error?: string | null;
  };
  defaults: {
    fps: number;
    quality: number;
    max_width: number;
  };
  capabilities: {
    power_actions: boolean;
    file_transfer: boolean;
  };
}

export interface SystemMetrics {
  hostname: string;
  os: string;
  cpu_percent: number;
  memory_percent: number;
  memory_used_gb: number;
  memory_total_gb: number;
  battery: {
    percent: number;
    plugged: boolean;
  } | null;
  volume: {
    available: boolean;
    level: number;
    muted: boolean;
  };
}

export interface FileEntry {
  name: string;
  path: string;
  is_dir: boolean;
  size: number;
  mtime: number;
}

export interface FileRootsResponse {
  restricted: boolean;
  quick: { name: string; path: string }[];
  drives: { name: string; path: string }[];
}

export type ActiveDrawer =
  | null
  | 'keyboard'
  | 'shortcuts'
  | 'camera'
  | 'system'
  | 'files'
  | 'settings'
  | 'connection'
  | 'gestures';

export type SingleFingerAction = 'drag' | 'scroll';

export interface ClientPreferences {
  scrollSensitivity: number;
  naturalScroll: boolean;
  showStatsHud: boolean;
}

export interface DesktopState {
  is_admin: boolean;
  is_system: boolean;
  can_control_lockscreen: boolean;
  desktop_name: string;
  is_locked: boolean;
  keep_awake: boolean;
}

export interface WolAdapterInfo {
  interface: string;
  mac: string;
  ip: string;
  broadcast: string;
  up: string;
}

export interface PowerInfoResponse {
  privilege: DesktopState;
  wol_adapters: WolAdapterInfo[];
}

export interface StreamStats {
  fps: number;
  rttMs: number;
  kbps: number;
  frameWidth: number;
  frameHeight: number;
  codec: 'H.264' | 'JPEG';
}
