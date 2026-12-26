import React, { useEffect, useState } from 'react';
import {
  ClipboardCopy,
  ClipboardPaste,
  Copy,
  KeyRound,
  Lock,
  Monitor,
  Moon,
  Play,
  Power,
  RefreshCw,
  RotateCcw,
  ShieldAlert,
  ShieldCheck,
  SkipBack,
  SkipForward,
  Sliders,
  Square,
  Sun,
  Unlock,
  Volume2,
  VolumeX,
  Wifi,
  X,
  Zap,
} from 'lucide-react';
import { api } from '../lib/api';
import type { DesktopState, MonitorInfo, SystemMetrics, WolAdapterInfo } from '../types';

interface Props {
  monitors: MonitorInfo[];
  activeMonitor: number;
  onSelectMonitor: (idx: number) => void;
  latestRemoteClip: string;
  desktopState: DesktopState | null;
  onClose: () => void;
  onToast: (msg: string) => void;
}

export const SystemPanel: React.FC<Props> = ({
  monitors,
  activeMonitor,
  onSelectMonitor,
  latestRemoteClip,
  desktopState,
  onClose,
  onToast,
}) => {
  const [metrics, setMetrics] = useState<SystemMetrics | null>(null);
  const [vol, setVol] = useState(50);
  const [muted, setMuted] = useState(false);
  const [clipText, setClipText] = useState(latestRemoteClip);

  const [priv, setPriv] = useState<DesktopState | null>(desktopState);
  const [wolAdapters, setWolAdapters] = useState<WolAdapterInfo[]>([]);
  const [winPin, setWinPin] = useState('');
  const [unlocking, setUnlocking] = useState(false);
  const [wolTargetMac, setWolTargetMac] = useState('');

  const loadMetrics = () => {
    api
      .getSystemStatus()
      .then((m) => {
        setMetrics(m);
        if (m.volume?.available) {
          setVol(m.volume.level);
          setMuted(m.volume.muted);
        }
      })
      .catch(() => {});
  };

  const loadPowerInfo = () => {
    api
      .getPowerInfo()
      .then((res) => {
        setPriv(res.privilege);
        setWolAdapters(res.wol_adapters || []);
      })
      .catch(() => {});
  };

  useEffect(() => {
    loadMetrics();
    loadPowerInfo();
    api
      .getClipboard()
      .then((res) => {
        if (res.text) setClipText(res.text);
      })
      .catch(() => {});
    const timer = window.setInterval(loadMetrics, 3500);
    return () => window.clearInterval(timer);
  }, []);

  const handleVolumeChange = async (next: number) => {
    setVol(next);
    try {
      const res = await api.setVolume({ level: next, muted: false });
      if (res.available) setMuted(res.muted);
    } catch {
      // Ignore
    }
  };

  const handleToggleMute = async () => {
    const nextMuted = !muted;
    setMuted(nextMuted);
    try {
      const res = await api.setVolume({ muted: nextMuted });
      if (!res.available) await api.sendMedia('vol_mute');
    } catch {
      await api.sendMedia('vol_mute').catch(() => {});
    }
  };

  const handleMedia = async (action: string, label: string) => {
    try {
      await api.sendMedia(action);
      onToast(label);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '执行失败');
    }
  };

  const handlePower = async (action: string, confirmText?: string) => {
    if (confirmText && !window.confirm(confirmText)) return;
    try {
      const res = await api.sendPower(action);
      onToast(res.message);
      window.setTimeout(loadPowerInfo, 700);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '执行失败');
    }
  };

  const handleToggleKeepAwake = async () => {
    const next = !(priv?.keep_awake ?? false);
    try {
      const res = await api.setKeepAwake(next);
      setPriv((p) => (p ? { ...p, keep_awake: res.keep_awake } : p));
      onToast(res.message);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '切换失败');
    }
  };

  const handleWakeScreen = async () => {
    try {
      const res = await api.wakeScreen();
      onToast(res.message);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '唤醒失败');
    }
  };

  const handleUnlock = async () => {
    if (!winPin.trim() || unlocking) return;
    setUnlocking(true);
    try {
      const res = await api.unlockWindows(winPin);
      setWinPin('');
      onToast(res.message);
      window.setTimeout(loadPowerInfo, 1200);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '解锁失败');
    } finally {
      setUnlocking(false);
    }
  };

  const handleSendWol = async () => {
    if (!wolTargetMac.trim()) {
      onToast('请输入目标电脑的 MAC 地址');
      return;
    }
    try {
      const res = await api.sendWol(wolTargetMac.trim());
      onToast(res.message);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '发送失败');
    }
  };

  const pullClipboard = async () => {
    try {
      const res = await api.getClipboard();
      setClipText(res.text);
      if (res.text && navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(res.text).catch(() => {});
        onToast('已读取电脑剪贴板并复制到 iPad');
      } else {
        onToast(res.text ? '已读取电脑剪贴板' : '电脑剪贴板为空');
      }
    } catch {
      onToast('读取电脑剪贴板失败');
    }
  };

  const pushClipboard = async (autoPaste: boolean) => {
    try {
      await api.setClipboard(clipText, autoPaste);
      onToast(autoPaste ? '已同步并粘贴到电脑 (Ctrl+V)' : '已写入电脑剪贴板');
    } catch {
      onToast('写入电脑剪贴板失败');
    }
  };

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet-card" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <Sliders size={18} color="#60a5fa" />
            <span>系统级电源、锁屏解锁、音量与剪贴板</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          {metrics && (
            <div className="metrics-row">
              <div className="metric-box">
                <div className="metric-title">CPU 占用</div>
                <div className="metric-val">{metrics.cpu_percent}%</div>
              </div>
              <div className="metric-box">
                <div className="metric-title">内存占用</div>
                <div className="metric-val">{metrics.memory_percent}%</div>
              </div>
              <div className="metric-box">
                <div className="metric-title">电脑电量</div>
                <div className="metric-val">
                  {metrics.battery
                    ? `${metrics.battery.percent}%${metrics.battery.plugged ? ' ⚡' : ''}`
                    : '电源供电'}
                </div>
              </div>
            </div>
          )}

          {/* System-level Lock / Unlock / Keep-Awake */}
          <div className="section-label">锁屏、解锁与屏幕唤醒</div>
          <div
            style={{
              padding: '10px 12px',
              borderRadius: 13,
              background: priv?.can_control_lockscreen
                ? 'rgba(34, 197, 94, 0.14)'
                : 'rgba(245, 158, 11, 0.14)',
              border: priv?.can_control_lockscreen
                ? '1px solid rgba(34, 197, 94, 0.35)'
                : '1px solid rgba(245, 158, 11, 0.35)',
              fontSize: 12.5,
              marginBottom: 10,
              display: 'flex',
              alignItems: 'center',
              gap: 8,
              lineHeight: 1.5,
            }}
          >
            {priv?.can_control_lockscreen ? (
              <>
                <ShieldCheck size={18} color="#86efac" style={{ flexShrink: 0 }} />
                <span>
                  <strong>SYSTEM 系统级服务已运行</strong>（当前桌面：{priv.is_locked ? '锁屏界面' : '已解锁桌面'}），支持开机登录前连接、锁屏画面显示与远程解锁。
                </span>
              </>
            ) : (
              <>
                <ShieldAlert size={18} color="#fcd34d" style={{ flexShrink: 0 }} />
                <span>
                  当前为普通运行模式。如需<strong>开机自启 + 锁屏后可见并输入密码解锁</strong>，请在电脑右键管理员运行 <code>install_service.bat</code>。
                </span>
              </>
            )}
          </div>

          <div className="kbd-input-row" style={{ marginBottom: 10 }}>
            <input
              className="kbd-text-input"
              type="password"
              placeholder="输入 Windows 开机 PIN 或密码以远程解锁..."
              value={winPin}
              onChange={(e) => setWinPin(e.target.value)}
              onKeyDown={(e) => e.key === 'Enter' && handleUnlock()}
            />
            <button
              className="kbd-send-btn"
              disabled={unlocking || !winPin.trim()}
              onClick={handleUnlock}
              style={{ display: 'inline-flex', alignItems: 'center', gap: 6 }}
            >
              <Unlock size={15} />
              <span>{unlocking ? '解锁中' : '解锁'}</span>
            </button>
          </div>

          <div className="row-group" style={{ marginBottom: 10 }}>
            <button className="pill-btn" onClick={() => handlePower('lock')}>
              <Lock size={15} /> 立即锁屏
            </button>
            <button className="pill-btn" onClick={() => handlePower('display_off')}>
              <Monitor size={15} /> 关闭显示器
            </button>
            <button className="pill-btn active" onClick={handleWakeScreen}>
              <Sun size={15} /> 唤醒屏幕
            </button>
            <button
              className={`pill-btn ${priv?.keep_awake ? 'success' : ''}`}
              onClick={handleToggleKeepAwake}
            >
              <Zap size={15} /> {priv?.keep_awake ? '防休眠常驻：开' : '防休眠常驻：关'}
            </button>
          </div>

          <div className="row-group">
            <button
              className="pill-btn"
              onClick={() => handlePower('sleep', '确认让电脑进入睡眠状态吗？')}
            >
              <Moon size={15} /> 睡眠
            </button>
            <button
              className="pill-btn danger"
              onClick={() => handlePower('restart', '确认 5 秒后重启电脑吗？（如已安装系统服务，重启后会自动重连）')}
            >
              <RefreshCw size={15} /> 重启
            </button>
            <button
              className="pill-btn danger"
              onClick={() => handlePower('shutdown', '确认 5 秒后关闭电脑吗？')}
            >
              <Power size={15} /> 关机
            </button>
            <button className="pill-btn success" onClick={() => handlePower('cancel_shutdown')}>
              <RotateCcw size={15} /> 取消关机
            </button>
          </div>

          {/* Wake-on-LAN / Remote Boot Info */}
          <div className="section-label">远程开机 / Wake-on-LAN 信息</div>
          <div
            style={{
              padding: '10px 12px',
              borderRadius: 13,
              background: 'var(--surface-light)',
              border: '1px solid var(--border)',
              fontSize: 12,
              lineHeight: 1.6,
              color: 'var(--text-muted)',
              marginBottom: 8,
            }}
          >
            {wolAdapters.length > 0 && (
              <div style={{ marginBottom: 6 }}>
                {wolAdapters.map((a) => (
                  <div
                    key={a.mac}
                    style={{
                      display: 'flex',
                      alignItems: 'center',
                      justifyContent: 'space-between',
                      color: 'var(--text)',
                      fontFamily: 'monospace',
                      marginBottom: 3,
                    }}
                  >
                    <span>
                      <Wifi size={12} style={{ marginRight: 5 }} />
                      {a.interface}: {a.mac}
                    </span>
                    <button
                      className="mini-icon-btn"
                      onClick={() => {
                        navigator.clipboard?.writeText(a.mac).catch(() => {});
                        onToast(`已复制 MAC: ${a.mac}`);
                      }}
                      title="复制 MAC 地址"
                    >
                      <Copy size={13} />
                    </button>
                  </div>
                ))}
              </div>
            )}
            <div>
              <strong style={{ color: 'var(--text)' }}>远程开机建议：</strong>
              日常建议点上方「<strong>防休眠常驻 + 关闭显示器</strong>」，笔记本极低功耗且 iPad 随时秒唤醒；若需彻底断电后远程开机，可使用「智能插座 + BIOS 开启 AC Power Loss 自动开机」或局域网有线 WoL。
            </div>
          </div>

          <div className="kbd-input-row">
            <input
              className="kbd-text-input"
              type="text"
              placeholder="发送 WoL 唤醒局域网其他电脑 (输入 MAC 如 AA:BB:CC:DD:EE:FF)"
              value={wolTargetMac}
              onChange={(e) => setWolTargetMac(e.target.value)}
            />
            <button className="kbd-send-btn" onClick={handleSendWol}>
              <KeyRound size={15} />
            </button>
          </div>

          {monitors.length > 1 && (
            <>
              <div className="section-label">显示器切换</div>
              <div className="row-group">
                {monitors.map((m) => (
                  <button
                    key={m.index}
                    className={`pill-btn ${activeMonitor === m.index ? 'active' : ''}`}
                    onClick={() => {
                      onSelectMonitor(m.index);
                      onToast(`已切换到 ${m.name}`);
                    }}
                  >
                    <Monitor size={15} />
                    <span>{m.name}</span>
                  </button>
                ))}
              </div>
            </>
          )}

          <div className="section-label">电脑音量与媒体控制</div>
          <div className="slider-row" style={{ marginBottom: 10 }}>
            <button className="mini-icon-btn" onClick={handleToggleMute} title="静音/取消静音">
              {muted ? <VolumeX size={18} color="#fca5a5" /> : <Volume2 size={18} color="#60a5fa" />}
            </button>
            <input
              type="range"
              min={0}
              max={100}
              value={vol}
              onChange={(e) => handleVolumeChange(Number(e.target.value))}
            />
            <span style={{ width: 40, textAlign: 'right', fontSize: 13, fontWeight: 600 }}>
              {muted ? '静音' : `${vol}%`}
            </span>
          </div>

          <div className="row-group">
            <button className="pill-btn" onClick={() => handleMedia('prev', '上一曲')}>
              <SkipBack size={15} /> 上一曲
            </button>
            <button className="pill-btn active" onClick={() => handleMedia('play_pause', '播放 / 暂停')}>
              <Play size={15} /> 播放 / 暂停
            </button>
            <button className="pill-btn" onClick={() => handleMedia('next', '下一曲')}>
              <SkipForward size={15} /> 下一曲
            </button>
            <button className="pill-btn" onClick={() => handleMedia('stop', '停止播放')}>
              <Square size={14} /> 停止
            </button>
          </div>

          <div className="section-label">剪贴板双向同步</div>
          <textarea
            className="clipboard-box"
            placeholder="在此输入或粘贴文本，双向同步至 Windows 剪贴板..."
            value={clipText}
            onChange={(e) => setClipText(e.target.value)}
          />
          <div className="row-group" style={{ marginTop: 8 }}>
            <button className="pill-btn" onClick={pullClipboard}>
              <ClipboardCopy size={15} /> 从电脑读取
            </button>
            <button className="pill-btn" onClick={() => pushClipboard(false)}>
              <ClipboardPaste size={15} /> 同步到电脑
            </button>
            <button className="pill-btn active" onClick={() => pushClipboard(true)}>
              <ClipboardPaste size={15} /> 同步并粘贴 (Ctrl+V)
            </button>
          </div>
        </div>
      </div>
    </div>
  );
};
