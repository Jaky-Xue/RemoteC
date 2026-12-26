import React, { useEffect, useRef, useState } from 'react';
import { Camera, Download, ExternalLink, FlipHorizontal, X } from 'lucide-react';
import { api } from '../lib/api';

interface Props {
  token: string;
  onClose: () => void;
  onToast: (msg: string) => void;
}

export const CameraModal: React.FC<Props> = ({ token, onClose, onToast }) => {
  const [devices, setDevices] = useState<{ name: string; is_default: boolean }[]>([]);
  const [selectedDevice, setSelectedDevice] = useState<string>('');
  const [status, setStatus] = useState<'connecting' | 'live' | 'error'>('connecting');
  const [errorMsg, setErrorMsg] = useState<string>('');
  const [resText, setResText] = useState<string>('');
  const [mirrored, setMirrored] = useState<boolean>(false);

  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const lastBlobRef = useRef<Blob | null>(null);

  useEffect(() => {
    api
      .listCameras()
      .then((res) => {
        const list = res.devices || [];
        setDevices(list);
        if (list.length > 0) {
          setSelectedDevice(list[0].name);
        } else {
          setSelectedDevice('Integrated Camera');
        }
      })
      .catch(() => {
        setSelectedDevice('Integrated Camera');
      });
  }, []);

  useEffect(() => {
    if (!selectedDevice || !token) return;
    setStatus('connecting');
    setErrorMsg('');

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const url = `${proto}//${window.location.host}/ws/camera?token=${encodeURIComponent(token)}&device=${encodeURIComponent(selectedDevice)}`;
    const ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';

    let closed = false;
    let decoding = false;

    ws.onmessage = (ev) => {
      if (closed) return;
      if (typeof ev.data === 'string') {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === 'camera_info') {
            setStatus('live');
            setResText(`${msg.width}×${msg.height}`);
          } else if (msg.type === 'camera_error') {
            setStatus('error');
            setErrorMsg(msg.message || '无法打开摄像头');
          }
        } catch {
          // Ignore
        }
        return;
      }

      if (ev.data instanceof ArrayBuffer) {
        const blob = new Blob([ev.data], { type: 'image/jpeg' });
        lastBlobRef.current = blob;
        if (decoding) return;
        decoding = true;
        createImageBitmap(blob)
          .then((bmp) => {
            if (closed) {
              bmp.close();
              return;
            }
            const canvas = canvasRef.current;
            if (canvas) {
              if (canvas.width !== bmp.width || canvas.height !== bmp.height) {
                canvas.width = bmp.width;
                canvas.height = bmp.height;
                setResText(`${bmp.width}×${bmp.height}`);
              }
              const ctx = canvas.getContext('2d', { alpha: false });
              ctx?.drawImage(bmp, 0, 0);
            }
            bmp.close();
            setStatus('live');
          })
          .catch(() => {})
          .finally(() => {
            decoding = false;
          });
      }
    };

    ws.onerror = () => {
      if (!closed) {
        setStatus('error');
        setErrorMsg('摄像头连接异常');
      }
    };

    return () => {
      closed = true;
      try {
        ws.close();
      } catch {
        // Ignore
      }
    };
  }, [selectedDevice, token]);

  const handleSnapshot = () => {
    const blob = lastBlobRef.current;
    if (!blob) {
      onToast('尚未获取到画面');
      return;
    }
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
    a.href = url;
    a.download = `RemoteC-Cam-${stamp}.jpg`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    window.setTimeout(() => URL.revokeObjectURL(url), 1500);
    onToast('已拍照并保存图片');
  };

  const handleOpenWinApp = async () => {
    try {
      const res = await api.openCameraApp();
      onToast(res.message);
      onClose();
    } catch (err) {
      onToast(err instanceof Error ? err.message : '打开相机失败');
    }
  };

  return (
    <div className="sheet-backdrop center" onClick={onClose}>
      <div className="sheet-card" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <Camera size={18} color="#60a5fa" />
            <span>电脑摄像头实时画面</span>
            {resText && (
              <span style={{ fontSize: 12, color: 'var(--text-muted)', fontWeight: 500 }}>
                {resText}
              </span>
            )}
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          <div
            style={{
              position: 'relative',
              width: '100%',
              aspectRatio: '16 / 9',
              borderRadius: 16,
              overflow: 'hidden',
              background: '#05070c',
              border: '1px solid var(--border)',
              display: 'flex',
              alignItems: 'center',
              justifyContent: 'center',
              marginBottom: 14,
            }}
          >
            <canvas
              ref={canvasRef}
              style={{
                width: '100%',
                height: '100%',
                objectFit: 'contain',
                transform: mirrored ? 'scaleX(-1)' : 'none',
                display: status === 'error' ? 'none' : 'block',
              }}
            />
            {status === 'connecting' && (
              <div style={{ position: 'absolute', color: 'var(--text-muted)', fontSize: 14 }}>
                正在开启电脑摄像头...
              </div>
            )}
            {status === 'error' && (
              <div style={{ padding: 20, textAlign: 'center', color: '#fca5a5', fontSize: 13 }}>
                {errorMsg || '无法访问摄像头（可能正被其他应用占用）'}
              </div>
            )}
          </div>

          <div className="row-group" style={{ justifyContent: 'space-between' }}>
            <div className="row-group">
              <button className="pill-btn active" onClick={handleSnapshot} disabled={status !== 'live'}>
                <Download size={15} /> 拍照保存
              </button>
              <button
                className={`pill-btn ${mirrored ? 'active' : ''}`}
                onClick={() => setMirrored((m) => !m)}
              >
                <FlipHorizontal size={15} /> 镜像
              </button>
              <button className="pill-btn" onClick={handleOpenWinApp}>
                <ExternalLink size={15} /> 打开电脑相机 App
              </button>
            </div>
          </div>

          {devices.length > 1 && (
            <>
              <div className="section-label">切换摄像头设备</div>
              <div className="row-group">
                {devices.map((d) => (
                  <button
                    key={d.name}
                    className={`pill-btn ${selectedDevice === d.name ? 'active' : ''}`}
                    onClick={() => setSelectedDevice(d.name)}
                  >
                    <Camera size={14} /> {d.name}
                  </button>
                ))}
              </div>
            </>
          )}

          <div style={{ marginTop: 10, fontSize: 12, color: 'var(--text-muted)' }}>
            关闭此窗口后会自动释放并关闭电脑摄像头指示灯。
          </div>
        </div>
      </div>
    </div>
  );
};
