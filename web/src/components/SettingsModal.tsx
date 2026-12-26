import React, { useState } from 'react';
import { LogOut, Settings, ShieldCheck, X } from 'lucide-react';
import { api } from '../lib/api';
import type { ClientPreferences, StreamSettings, StreamStats } from '../types';

interface Props {
  stream: StreamSettings;
  stats: StreamStats;
  onUpdateStream: (patch: Partial<StreamSettings>) => void;
  prefs: ClientPreferences;
  onUpdatePrefs: (patch: Partial<ClientPreferences>) => void;
  audioVolume: number;
  onAudioVolumeChange: (v: number) => void;
  onLogout: () => void;
  onClose: () => void;
  onToast: (msg: string) => void;
}

const WIDTH_PRESETS = [
  { label: '原生 2.8K (点对点)', value: 0 },
  { label: '超清 2240', value: 2240 },
  { label: '流畅 1920', value: 1920 },
  { label: '省流 1440', value: 1440 },
];

const FPS_PRESETS = [60, 90, 120];

export const SettingsModal: React.FC<Props> = ({
  stream,
  stats,
  onUpdateStream,
  prefs,
  onUpdatePrefs,
  audioVolume,
  onAudioVolumeChange,
  onLogout,
  onClose,
  onToast,
}) => {
  const [newPin, setNewPin] = useState('');

  const handleSavePin = async () => {
    if (newPin.trim().length < 4) {
      onToast('访问密码长度至少 4 位');
      return;
    }
    try {
      await api.changePin(newPin.trim());
      setNewPin('');
      onToast('访问密码/PIN 已更新，下次登录生效');
    } catch (err) {
      onToast(err instanceof Error ? err.message : '修改失败');
    }
  };

  return (
    <div className="sheet-backdrop center" onClick={onClose}>
      <div className="sheet-card compact" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <Settings size={18} color="#60a5fa" />
            <span>画面、触控与安全设置</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          <div className="metrics-row" style={{ marginBottom: 14 }}>
            <div className="metric-box">
              <div className="metric-title">传输解码</div>
              <div className="metric-val" style={{ fontSize: 15, color: stats.codec === 'H.264' ? '#86efac' : '#cbd5e1' }}>
                {stats.codec}
              </div>
            </div>
            <div className="metric-box">
              <div className="metric-title">当前分辨率</div>
              <div className="metric-val" style={{ fontSize: 15 }}>
                {stats.frameWidth > 0 ? `${stats.frameWidth}×${stats.frameHeight}` : '--'}
              </div>
            </div>
            <div className="metric-box">
              <div className="metric-title">帧率 / 延迟</div>
              <div className="metric-val" style={{ fontSize: 15 }}>
                {stats.fps} FPS · {stats.rttMs}ms
              </div>
            </div>
          </div>

          <div className="section-label">画面清晰度</div>
          <div className="row-group">
            {WIDTH_PRESETS.map((p) => (
              <button
                key={p.value}
                className={`pill-btn ${stream.max_width === p.value ? 'active' : ''}`}
                onClick={() => onUpdateStream({ max_width: p.value })}
              >
                {p.label}
              </button>
            ))}
          </div>

          <div className="section-label">目标帧率 (FPS)</div>
          <div className="row-group">
            {FPS_PRESETS.map((fps) => (
              <button
                key={fps}
                className={`pill-btn ${stream.fps === fps ? 'active' : ''}`}
                onClick={() => onUpdateStream({ fps })}
              >
                {fps} FPS
              </button>
            ))}
          </div>

          <div className="section-label">画质清晰度 ({stream.quality}%)</div>
          <div className="slider-row">
            <input
              type="range"
              min={50}
              max={95}
              value={stream.quality}
              onChange={(e) => onUpdateStream({ quality: Number(e.target.value) })}
            />
          </div>

          <div className="section-label">触控手势与音频</div>
          <div className="slider-row" style={{ marginBottom: 8 }}>
            <span style={{ fontSize: 13, width: 92 }}>双指滚动速度</span>
            <input
              type="range"
              min={0.6}
              max={3.0}
              step={0.1}
              value={prefs.scrollSensitivity}
              onChange={(e) => onUpdatePrefs({ scrollSensitivity: Number(e.target.value) })}
            />
            <span style={{ fontSize: 12, width: 34, textAlign: 'right' }}>
              {prefs.scrollSensitivity.toFixed(1)}x
            </span>
          </div>

          <div className="slider-row" style={{ marginBottom: 10 }}>
            <span style={{ fontSize: 13, width: 92 }}>回传音量</span>
            <input
              type="range"
              min={0}
              max={1}
              step={0.05}
              value={audioVolume}
              onChange={(e) => onAudioVolumeChange(Number(e.target.value))}
            />
            <span style={{ fontSize: 12, width: 34, textAlign: 'right' }}>
              {Math.round(audioVolume * 100)}%
            </span>
          </div>

          <div className="setting-row">
            <div>
              <div style={{ fontSize: 14, fontWeight: 600 }}>自然滚动方向</div>
              <div style={{ fontSize: 12, color: 'var(--text-muted)' }}>
                双指拖动页面内容，与 iPad 手感一致
              </div>
            </div>
            <button
              className={`switch-toggle ${prefs.naturalScroll ? 'on' : ''}`}
              onClick={() => onUpdatePrefs({ naturalScroll: !prefs.naturalScroll })}
            />
          </div>

          <div className="setting-row">
            <div>
              <div style={{ fontSize: 14, fontWeight: 600 }}>显示实时帧率与延迟 HUD</div>
            </div>
            <button
              className={`switch-toggle ${prefs.showStatsHud ? 'on' : ''}`}
              onClick={() => onUpdatePrefs({ showStatsHud: !prefs.showStatsHud })}
            />
          </div>

          <div
            style={{
              marginTop: 8,
              padding: '10px 12px',
              borderRadius: 12,
              background: 'var(--surface-light)',
              fontSize: 12,
              color: 'var(--text-muted)',
              lineHeight: 1.6,
            }}
          >
            <strong style={{ color: 'var(--text)' }}>直触手势说明：</strong>
            单指轻点=左键 · 连续轻点=双击 · 单指拖动=拖拽 · 双指轻点或单指长按=右键 · 双指滑动=滚动 · 双指捏合=放大画面
          </div>

          <div className="section-label">安全访问密码 / PIN</div>
          <div className="kbd-input-row">
            <input
              className="kbd-text-input"
              type="password"
              placeholder="输入新的访问密码（4~32位）"
              value={newPin}
              onChange={(e) => setNewPin(e.target.value)}
            />
            <button className="kbd-send-btn" onClick={handleSavePin}>
              <ShieldCheck size={16} />
            </button>
          </div>

          <div style={{ marginTop: 18 }}>
            <button className="pill-btn danger" style={{ width: '100%', justifyContent: 'center' }} onClick={onLogout}>
              <LogOut size={16} /> 退出登录并断开会话
            </button>
          </div>
        </div>
      </div>
    </div>
  );
};
