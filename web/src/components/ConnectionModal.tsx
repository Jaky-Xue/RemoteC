import React, { useEffect, useState } from 'react';
import { Copy, Globe, QrCode, Wifi, X } from 'lucide-react';
import { api } from '../lib/api';
import type { ServerInfo } from '../types';

interface Props {
  onClose: () => void;
  onToast: (msg: string) => void;
}

export const ConnectionModal: React.FC<Props> = ({ onClose, onToast }) => {
  const [info, setInfo] = useState<ServerInfo | null>(null);

  useEffect(() => {
    api
      .getInfo()
      .then(setInfo)
      .catch(() => {});
  }, []);

  const copyText = (text: string) => {
    navigator.clipboard?.writeText(text).then(
      () => onToast('已复制地址'),
      () => onToast(text)
    );
  };

  return (
    <div className="sheet-backdrop center" onClick={onClose}>
      <div className="sheet-card compact" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <QrCode size={18} color="#60a5fa" />
            <span>连接二维码与远程访问</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body" style={{ textAlign: 'center' }}>
          {info ? (
            <>
              <div className="qr-box">
                <img src={info.qr_data_url} alt="LAN QR Code" />
              </div>

              <div className="section-label" style={{ textAlign: 'left', marginTop: 18 }}>
                <Wifi size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                局域网直连地址
              </div>
              <div style={{ display: 'flex', flexDirection: 'column', gap: 6 }}>
                {info.lan_urls.map((url) => (
                  <button
                    key={url}
                    className="pill-btn"
                    style={{ justifyContent: 'space-between', width: '100%' }}
                    onClick={() => copyText(url)}
                  >
                    <span style={{ fontFamily: 'monospace' }}>{url}</span>
                    <Copy size={14} />
                  </button>
                ))}
              </div>

              {info.public_url && (
                <>
                  <div className="section-label" style={{ textAlign: 'left' }}>
                    <Globe size={13} style={{ verticalAlign: 'middle', marginRight: 5 }} />
                    公网远程地址
                  </div>
                  <button
                    className="pill-btn active"
                    style={{ justifyContent: 'space-between', width: '100%' }}
                    onClick={() => copyText(info.public_url)}
                  >
                    <span style={{ fontFamily: 'monospace' }}>{info.public_url}</span>
                    <Copy size={14} />
                  </button>
                </>
              )}

              <div
                style={{
                  marginTop: 16,
                  padding: '12px 14px',
                  borderRadius: 14,
                  background: 'var(--surface-light)',
                  border: '1px solid var(--border)',
                  textAlign: 'left',
                  fontSize: 12.5,
                  lineHeight: 1.65,
                  color: 'var(--text-muted)',
                }}
              >
                <div>
                  <strong style={{ color: 'var(--text)' }}>iPad 全屏 App 模式：</strong>
                  在 Safari 点击右上角「分享」→「添加到主屏幕」，即可无地址栏全屏操控。
                </div>
                <div style={{ marginTop: 6 }}>
                  <strong style={{ color: 'var(--text)' }}>外出公网控制：</strong>
                  推荐使用 <strong>Tailscale</strong>（电脑和 iPad 登录同一账号，访问 Tailscale IP:8765）或{' '}
                  <strong>Cloudflare Tunnel</strong> 暴露 HTTPS 域名，并设置强密码。
                </div>
              </div>
            </>
          ) : (
            <div style={{ padding: 24, color: 'var(--text-muted)' }}>正在加载连接信息...</div>
          )}
        </div>
      </div>
    </div>
  );
};
