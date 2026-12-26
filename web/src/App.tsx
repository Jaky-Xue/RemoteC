import React, { useCallback, useEffect, useRef, useState } from 'react';
import { api, getSavedToken, saveToken } from './lib/api';
import { RemoteAudioPlayer } from './lib/audioPlayer';
import { RemoteWsClient, type VideoFramePayload } from './lib/wsClient';
import type {
  ActiveDrawer,
  ClientPreferences,
  DesktopState,
  MonitorInfo,
  SingleFingerAction,
  StreamSettings,
  StreamStats,
} from './types';
import { LoginScreen } from './components/LoginScreen';
import { DesktopCanvas } from './components/DesktopCanvas';
import { FloatingDock } from './components/FloatingDock';
import { KeyboardPanel } from './components/KeyboardPanel';
import { ShortcutDeck } from './components/ShortcutDeck';
import { SystemPanel } from './components/SystemPanel';
import { FileManager } from './components/FileManager';
import { SettingsModal } from './components/SettingsModal';
import { ConnectionModal } from './components/ConnectionModal';
import { GestureGuideModal } from './components/GestureGuideModal';
import { CameraModal } from './components/CameraModal';

const PREFS_KEY = 'remotec_client_prefs_v3';

const DEFAULT_PREFS: ClientPreferences = {
  scrollSensitivity: 1.6,
  naturalScroll: true,
  showStatsHud: false,
};

function loadPrefs(): ClientPreferences {
  try {
    const raw = localStorage.getItem(PREFS_KEY);
    if (raw) return { ...DEFAULT_PREFS, ...JSON.parse(raw) };
  } catch {
    // Ignore
  }
  return DEFAULT_PREFS;
}

export const App: React.FC = () => {
  const [token, setToken] = useState<string | null>(null);
  const [authChecked, setAuthChecked] = useState(false);
  const [deviceName, setDeviceName] = useState('Windows PC');

  const [connStatus, setConnStatus] = useState<'connecting' | 'connected' | 'disconnected'>('connecting');
  const [monitors, setMonitors] = useState<MonitorInfo[]>([]);
  const [stream, setStream] = useState<StreamSettings>({
    monitor: 1,
    fps: 120,
    quality: 88,
    max_width: 0,
  });
  const [stats, setStats] = useState<StreamStats>({
    fps: 0,
    rttMs: 0,
    kbps: 0,
    frameWidth: 0,
    frameHeight: 0,
    codec: 'JPEG',
  });
  const [desktopState, setDesktopState] = useState<DesktopState | null>(null);

  const [dockCollapsed, setDockCollapsed] = useState(false);
  const [singleFingerAction, setSingleFingerAction] = useState<SingleFingerAction>('drag');
  const [activeDrawer, setActiveDrawer] = useState<ActiveDrawer>(null);
  const [prefs, setPrefs] = useState<ClientPreferences>(loadPrefs);
  const [latestRemoteClip, setLatestRemoteClip] = useState('');

  const [audioState, setAudioState] = useState<'off' | 'connecting' | 'playing' | 'error'>('off');
  const [audioVolume, setAudioVolume] = useState(1.0);
  const [toast, setToast] = useState<string | null>(null);

  const wsRef = useRef<RemoteWsClient | null>(null);
  const audioRef = useRef<RemoteAudioPlayer | null>(null);
  const frameHandlerRef = useRef<((f: VideoFramePayload) => void) | null>(null);
  const toastTimerRef = useRef<number | null>(null);

  const showToast = useCallback((msg: string) => {
    setToast(msg);
    if (toastTimerRef.current !== null) {
      window.clearTimeout(toastTimerRef.current);
    }
    toastTimerRef.current = window.setTimeout(() => setToast(null), 2200);
  }, []);

  useEffect(() => {
    const saved = getSavedToken();
    if (!saved) {
      setAuthChecked(true);
      return;
    }
    api
      .verify(saved)
      .then((res) => {
        setToken(saved);
        if (res.device_name) setDeviceName(res.device_name);
      })
      .catch(() => {
        saveToken(null);
      })
      .finally(() => setAuthChecked(true));
  }, []);

  useEffect(() => {
    if (!token) return;

    const client = new RemoteWsClient(token, {
      onStatus: (st) => {
        if (st === 'unauthorized') {
          saveToken(null);
          setToken(null);
          showToast('登录已过期，请重新验证');
          return;
        }
        setConnStatus(st);
      },
      onHello: (name, mons, strm, deskState) => {
        setDeviceName(name);
        setMonitors(mons);
        if (strm) setStream(strm);
        if (deskState) setDesktopState(deskState);
      },
      onMonitors: (mons) => setMonitors(mons),
      onDesktopState: (deskState) => setDesktopState(deskState),
      onFrame: (frame) => {
        if (frameHandlerRef.current) {
          frameHandlerRef.current(frame);
        } else {
          frame.bitmap?.close();
          frame.videoFrame?.close();
        }
      },
      onClipboardChanged: (text) => {
        setLatestRemoteClip(text);
      },
      onStats: (s) => setStats(s),
    });

    wsRef.current = client;
    client.connect();

    const audio = new RemoteAudioPlayer();
    audio.setVolume(audioVolume);
    audio.onStateChange = (st, detail) => {
      setAudioState(st);
      if (st === 'playing') showToast(`电脑音频已开启 (${detail || 'WASAPI'})`);
      if (st === 'error' && detail) showToast(detail);
    };
    audioRef.current = audio;

    return () => {
      audio.stop();
      audioRef.current = null;
      client.disconnect();
      wsRef.current = null;
    };
  }, [token, showToast]);

  // Forward physical iPad Bluetooth / Magic Keyboard events
  useEffect(() => {
    if (!token) return;

    const isEditableTarget = (el: EventTarget | null) => {
      if (!(el instanceof HTMLElement)) return false;
      const tag = el.tagName;
      return tag === 'INPUT' || tag === 'TEXTAREA' || el.isContentEditable;
    };

    const onKeyDown = (e: KeyboardEvent) => {
      if (activeDrawer !== null || isEditableTarget(e.target)) return;
      if (!e.code) return;
      e.preventDefault();
      wsRef.current?.sendKey(e.code, 'down');
    };

    const onKeyUp = (e: KeyboardEvent) => {
      if (activeDrawer !== null || isEditableTarget(e.target)) return;
      if (!e.code) return;
      e.preventDefault();
      wsRef.current?.sendKey(e.code, 'up');
    };

    const onBlur = () => {
      wsRef.current?.releaseKeys();
    };

    window.addEventListener('keydown', onKeyDown);
    window.addEventListener('keyup', onKeyUp);
    window.addEventListener('blur', onBlur);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('keyup', onKeyUp);
      window.removeEventListener('blur', onBlur);
    };
  }, [token, activeDrawer]);

  const updateStream = useCallback((patch: Partial<StreamSettings>) => {
    setStream((prev) => {
      const next = { ...prev, ...patch };
      wsRef.current?.updateStream(patch);
      return next;
    });
  }, []);

  const updatePrefs = useCallback((patch: Partial<ClientPreferences>) => {
    setPrefs((prev) => {
      const next = { ...prev, ...patch };
      try {
        localStorage.setItem(PREFS_KEY, JSON.stringify(next));
      } catch {
        // Ignore
      }
      return next;
    });
  }, []);

  const handleToggleAudio = useCallback(() => {
    const player = audioRef.current;
    if (!player || !token) return;
    if (audioState === 'playing' || audioState === 'connecting') {
      player.stop();
      showToast('电脑音频已关闭');
    } else {
      player.start(token);
    }
  }, [audioState, token, showToast]);

  const handleAudioVolume = useCallback((v: number) => {
    setAudioVolume(v);
    audioRef.current?.setVolume(v);
  }, []);

  const handleLogout = useCallback(() => {
    audioRef.current?.stop();
    wsRef.current?.disconnect();
    saveToken(null);
    setToken(null);
    setActiveDrawer(null);
  }, []);

  if (!authChecked) {
    return <div className="login-shell" />;
  }

  if (!token) {
    return (
      <LoginScreen
        onSuccess={(tok, name) => {
          saveToken(tok);
          setDeviceName(name);
          setToken(tok);
        }}
      />
    );
  }

  return (
    <div className="workspace">
      <DesktopCanvas
        wsClient={wsRef.current}
        monitor={stream.monitor}
        naturalScroll={prefs.naturalScroll}
        scrollSensitivity={prefs.scrollSensitivity}
        singleFingerAction={singleFingerAction}
        onToggleDock={() => setDockCollapsed((c) => !c)}
        onToast={showToast}
        frameRef={frameHandlerRef}
      />

      {prefs.showStatsHud && (
        <div className="stats-hud">
          <span className={`status-dot ${connStatus}`} />
          <span>{deviceName}</span>
          <span style={{ color: stats.codec === 'H.264' ? '#86efac' : '#cbd5e1', fontWeight: 600 }}>
            {stats.codec}
          </span>
          {stats.frameWidth > 0 && <span>{stats.frameWidth}×{stats.frameHeight}</span>}
          <span>{stats.fps} FPS</span>
          <span>{stats.rttMs} ms</span>
        </div>
      )}

      {desktopState?.is_locked && (
        <button
          className="zoom-reset-pill"
          style={{
            top: 'calc(var(--safe-top) + 64px)',
            left: '50%',
            right: 'auto',
            transform: 'translateX(-50%)',
            background: 'rgba(37, 99, 235, 0.9)',
            color: '#fff',
          }}
          onClick={() => setActiveDrawer('system')}
        >
          <span>🔒 电脑当前已锁屏 · 点击输入 PIN 远程解锁</span>
        </button>
      )}

      <FloatingDock
        collapsed={dockCollapsed}
        onToggleCollapse={() => setDockCollapsed((c) => !c)}
        singleFingerAction={singleFingerAction}
        onToggleSingleFingerAction={() => {
          const next: SingleFingerAction = singleFingerAction === 'drag' ? 'scroll' : 'drag';
          setSingleFingerAction(next);
          showToast(next === 'scroll' ? '单指滑屏模式：单指上下滑即可滚动页面' : '单指拖拽模式：单指拖动可拖窗口或框选');
        }}
        activeDrawer={activeDrawer}
        onSelectDrawer={setActiveDrawer}
        audioState={audioState}
        onToggleAudio={handleToggleAudio}
      />

      {activeDrawer === 'keyboard' && (
        <KeyboardPanel wsClient={wsRef.current} onClose={() => setActiveDrawer(null)} />
      )}

      {activeDrawer === 'shortcuts' && (
        <ShortcutDeck
          wsClient={wsRef.current}
          onClose={() => setActiveDrawer(null)}
          onToast={showToast}
        />
      )}

      {activeDrawer === 'camera' && (
        <CameraModal
          token={token}
          onClose={() => setActiveDrawer(null)}
          onToast={showToast}
        />
      )}

      {activeDrawer === 'system' && (
        <SystemPanel
          monitors={monitors}
          activeMonitor={stream.monitor}
          onSelectMonitor={(idx) => updateStream({ monitor: idx })}
          latestRemoteClip={latestRemoteClip}
          desktopState={desktopState}
          onClose={() => setActiveDrawer(null)}
          onToast={showToast}
        />
      )}

      {activeDrawer === 'files' && (
        <FileManager onClose={() => setActiveDrawer(null)} onToast={showToast} />
      )}

      {activeDrawer === 'settings' && (
        <SettingsModal
          stream={stream}
          stats={stats}
          onUpdateStream={updateStream}
          prefs={prefs}
          onUpdatePrefs={updatePrefs}
          audioVolume={audioVolume}
          onAudioVolumeChange={handleAudioVolume}
          onLogout={handleLogout}
          onClose={() => setActiveDrawer(null)}
          onToast={showToast}
        />
      )}

      {activeDrawer === 'connection' && (
        <ConnectionModal onClose={() => setActiveDrawer(null)} onToast={showToast} />
      )}

      {activeDrawer === 'gestures' && (
        <GestureGuideModal onClose={() => setActiveDrawer(null)} />
      )}

      {toast && <div className="toast-banner">{toast}</div>}
    </div>
  );
};
