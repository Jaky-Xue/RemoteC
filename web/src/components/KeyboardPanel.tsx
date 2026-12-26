import React, { useEffect, useRef, useState } from 'react';
import { Send, X } from 'lucide-react';
import type { RemoteWsClient } from '../lib/wsClient';

interface Props {
  wsClient: RemoteWsClient | null;
  onClose: () => void;
}

const MODIFIERS = [
  { id: 'ControlLeft', label: 'Ctrl+' },
  { id: 'AltLeft', label: 'Alt+' },
  { id: 'ShiftLeft', label: 'Shift+' },
  { id: 'MetaLeft', label: 'Win+' },
];

const QUICK_KEYS = [
  { code: 'MetaLeft', label: '⊞ Win' },
  { code: 'Escape', label: 'Esc' },
  { code: 'Tab', label: 'Tab' },
  { code: 'Backspace', label: '⌫' },
  { code: 'Delete', label: 'Del' },
  { code: 'Enter', label: 'Enter' },
  { code: 'ArrowLeft', label: '←' },
  { code: 'ArrowUp', label: '↑' },
  { code: 'ArrowDown', label: '↓' },
  { code: 'ArrowRight', label: '→' },
  { code: 'Home', label: 'Home' },
  { code: 'End', label: 'End' },
  { code: 'PageUp', label: 'PgUp' },
  { code: 'PageDown', label: 'PgDn' },
  { code: 'Space', label: 'Space' },
];

const FN_KEYS = Array.from({ length: 12 }, (_, i) => ({
  code: `F${i + 1}`,
  label: `F${i + 1}`,
}));

function charToKeyCode(ch: string): string | null {
  const upper = ch.toUpperCase();
  if (/^[A-Z]$/.test(upper)) return `Key${upper}`;
  if (/^[0-9]$/.test(ch)) return `Digit${ch}`;
  const map: Record<string, string> = {
    ' ': 'Space',
    '-': 'Minus',
    '=': 'Equal',
    '[': 'BracketLeft',
    ']': 'BracketRight',
    '\\': 'Backslash',
    ';': 'Semicolon',
    "'": 'Quote',
    ',': 'Comma',
    '.': 'Period',
    '/': 'Slash',
    '`': 'Backquote',
  };
  return map[ch] ?? null;
}

export const KeyboardPanel: React.FC<Props> = ({ wsClient, onClose }) => {
  const [text, setText] = useState('');
  const [latchedMods, setLatchedMods] = useState<string[]>([]);
  const [showFn, setShowFn] = useState(false);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const composingRef = useRef(false);

  useEffect(() => {
    const timer = window.setTimeout(() => inputRef.current?.focus(), 80);
    return () => {
      window.clearTimeout(timer);
      wsClient?.releaseKeys();
    };
  }, [wsClient]);

  const keepFocus = (e: React.MouseEvent) => {
    e.preventDefault();
  };

  const toggleModifier = (modCode: string) => {
    setLatchedMods((prev) =>
      prev.includes(modCode) ? prev.filter((m) => m !== modCode) : [...prev, modCode]
    );
  };

  const triggerKey = (code: string) => {
    if (!wsClient) return;
    if (latchedMods.length > 0) {
      wsClient.sendHotkey([...latchedMods, code]);
      setLatchedMods([]);
    } else {
      wsClient.sendKey(code, 'tap');
    }
  };

  const sendCurrentText = (useClipboard = false) => {
    if (!wsClient || !text) return;
    if (latchedMods.length > 0 && text.length === 1) {
      const keyCode = charToKeyCode(text);
      if (keyCode) {
        wsClient.sendHotkey([...latchedMods, keyCode]);
        setLatchedMods([]);
        setText('');
        return;
      }
    }
    wsClient.sendText(text, useClipboard);
    setText('');
  };

  const handleInputChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const val = e.target.value;
    // If modifiers (e.g. Ctrl+ / Win+ / Alt+) are armed and user taps a single ASCII key on iPad keyboard,
    // immediately fire the hotkey combo without needing to tap Send!
    if (!composingRef.current && latchedMods.length > 0 && val.length === 1 && wsClient) {
      const keyCode = charToKeyCode(val);
      if (keyCode) {
        wsClient.sendHotkey([...latchedMods, keyCode]);
        setLatchedMods([]);
        setText('');
        return;
      }
    }
    setText(val);
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.nativeEvent.isComposing || composingRef.current) return;
    if (e.key === 'Enter') {
      e.preventDefault();
      if (text) {
        sendCurrentText(false);
      } else {
        triggerKey('Enter');
      }
    } else if (e.key === 'Backspace' && text === '') {
      e.preventDefault();
      triggerKey('Backspace');
    } else if (e.key === 'Escape') {
      e.preventDefault();
      triggerKey('Escape');
    } else if (e.key === 'Tab') {
      e.preventDefault();
      triggerKey('Tab');
    }
  };

  const latchedLabels = MODIFIERS.filter((m) => latchedMods.includes(m.id))
    .map((m) => m.label.replace('+', ''))
    .join(' + ');

  return (
    <div className="kbd-dock">
      {latchedMods.length > 0 && (
        <div
          style={{
            fontSize: 12,
            color: '#93c5fd',
            display: 'flex',
            alignItems: 'center',
            justifyContent: 'space-between',
            padding: '2px 4px',
          }}
        >
          <span>组合键已激活：{latchedLabels} + （点击下方按键或直接输入字母立即触发）</span>
          <button
            onMouseDown={keepFocus}
            onClick={() => setLatchedMods([])}
            style={{ color: '#fca5a5', fontSize: 12, fontWeight: 600 }}
          >
            取消
          </button>
        </div>
      )}

      <div className="kbd-input-row">
        <input
          ref={inputRef}
          className="kbd-text-input"
          type="text"
          placeholder={
            latchedMods.length > 0
              ? `已按住 ${latchedLabels}，按任意字母键立即触发组合键...`
              : '在此输入中文/英文，点发送或回车输入电脑...'
          }
          value={text}
          onCompositionStart={() => {
            composingRef.current = true;
          }}
          onCompositionEnd={() => {
            composingRef.current = false;
          }}
          onChange={handleInputChange}
          onKeyDown={handleKeyDown}
        />
        <button
          className="kbd-send-btn"
          onMouseDown={keepFocus}
          onClick={() => sendCurrentText(false)}
          title="直接键入文字"
        >
          <Send size={16} />
        </button>
        <button
          className="key-chip"
          onMouseDown={keepFocus}
          onClick={() => sendCurrentText(true)}
          title="通过剪贴板粘贴发送（适合长段中文）"
        >
          粘贴发
        </button>
        <button className="icon-close-btn" onClick={onClose} aria-label="关闭键盘">
          <X size={18} />
        </button>
      </div>

      {/* Primary instant keys row: Win Start Menu, Esc, Tab, Backspace, Enter, Arrows */}
      <div className="kbd-keys-row">
        {QUICK_KEYS.map((k) => (
          <button
            key={k.code}
            className="key-chip"
            onMouseDown={keepFocus}
            onClick={() => triggerKey(k.code)}
          >
            {k.label}
          </button>
        ))}
      </div>

      {/* Combination modifiers row + Fn toggle */}
      <div className="kbd-keys-row">
        {MODIFIERS.map((m) => (
          <button
            key={m.id}
            className={`key-chip ${latchedMods.includes(m.id) ? 'latched' : ''}`}
            onMouseDown={keepFocus}
            onClick={() => toggleModifier(m.id)}
          >
            {m.label}
          </button>
        ))}

        <button
          className={`key-chip ${showFn ? 'latched' : ''}`}
          onMouseDown={keepFocus}
          onClick={() => setShowFn(!showFn)}
        >
          F1–F12
        </button>
      </div>

      {showFn && (
        <div className="kbd-keys-row">
          {FN_KEYS.map((k) => (
            <button
              key={k.code}
              className="key-chip"
              onMouseDown={keepFocus}
              onClick={() => triggerKey(k.code)}
            >
              {k.label}
            </button>
          ))}
        </div>
      )}
    </div>
  );
};
