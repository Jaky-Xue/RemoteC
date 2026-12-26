import React, { useEffect, useState } from 'react';
import { Lock, Monitor, ArrowRight } from 'lucide-react';
import { api } from '../lib/api';

interface Props {
  onSuccess: (token: string, deviceName: string) => void;
}

export const LoginScreen: React.FC<Props> = ({ onSuccess }) => {
  const [pin, setPin] = useState('');
  const [deviceName, setDeviceName] = useState('Windows 电脑');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    api
      .health()
      .then((res) => {
        if (res.device_name) setDeviceName(res.device_name);
      })
      .catch(() => {});
  }, []);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!pin.trim() || loading) return;
    setLoading(true);
    setError(null);
    try {
      const res = await api.login(pin.trim());
      onSuccess(res.token, res.device_name);
    } catch (err) {
      setError(err instanceof Error ? err.message : '登录失败');
    } finally {
      setLoading(false);
    }
  };

  return (
    <div className="login-shell">
      <form className="login-card" onSubmit={handleSubmit}>
        <div className="login-logo">
          <Monitor size={34} color="#fff" />
        </div>
        <h1>RemoteC</h1>
        <p className="login-sub">
          连接到 <strong>{deviceName}</strong>，请输入电脑端显示的访问 PIN / 密码
        </p>

        <input
          className="pin-input"
          type="password"
          inputMode="text"
          autoComplete="current-password"
          placeholder="输入 PIN / 密码"
          value={pin}
          onChange={(e) => setPin(e.target.value)}
          autoFocus
        />

        <button className="btn-primary" type="submit" disabled={loading || !pin.trim()}>
          <Lock size={17} />
          <span>{loading ? '正在验证...' : '解锁并连接'}</span>
          <ArrowRight size={17} />
        </button>

        {error && <div className="login-error">{error}</div>}
      </form>
    </div>
  );
};
