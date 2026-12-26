import React from 'react';
import { Sparkles, X } from 'lucide-react';
import type { RemoteWsClient } from '../lib/wsClient';

interface Props {
  wsClient: RemoteWsClient | null;
  onClose: () => void;
  onToast: (msg: string) => void;
}

interface ShortcutDef {
  name: string;
  label: string;
  keys: string[];
}

const GROUPS: { title: string; items: ShortcutDef[] }[] = [
  {
    title: 'Windows 常用系统操作',
    items: [
      { name: '显示桌面', label: 'Win + D', keys: ['win', 'd'] },
      { name: '切换窗口', label: 'Alt + Tab', keys: ['alt', 'tab'] },
      { name: '任务视图', label: 'Win + Tab', keys: ['win', 'tab'] },
      { name: '资源管理器', label: 'Win + E', keys: ['win', 'e'] },
      { name: '系统搜索', label: 'Win + S', keys: ['win', 's'] },
      { name: '系统设置', label: 'Win + I', keys: ['win', 'i'] },
      { name: '任务管理器', label: 'Ctrl+Shift+Esc', keys: ['ctrl', 'shift', 'esc'] },
      { name: '关闭当前窗口', label: 'Alt + F4', keys: ['alt', 'f4'] },
      { name: '区域截图', label: 'Win+Shift+S', keys: ['win', 'shift', 's'] },
      { name: '锁定电脑', label: 'Win + L', keys: ['win', 'l'] },
    ],
  },
  {
    title: '编辑与办公效率',
    items: [
      { name: '复制', label: 'Ctrl + C', keys: ['ctrl', 'c'] },
      { name: '粘贴', label: 'Ctrl + V', keys: ['ctrl', 'v'] },
      { name: '剪切', label: 'Ctrl + X', keys: ['ctrl', 'x'] },
      { name: '撤销', label: 'Ctrl + Z', keys: ['ctrl', 'z'] },
      { name: '重做', label: 'Ctrl + Y', keys: ['ctrl', 'y'] },
      { name: '全选', label: 'Ctrl + A', keys: ['ctrl', 'a'] },
      { name: '保存', label: 'Ctrl + S', keys: ['ctrl', 's'] },
      { name: '查找', label: 'Ctrl + F', keys: ['ctrl', 'f'] },
    ],
  },
  {
    title: '浏览器与标签页',
    items: [
      { name: '新建标签', label: 'Ctrl + T', keys: ['ctrl', 't'] },
      { name: '关闭标签', label: 'Ctrl + W', keys: ['ctrl', 'w'] },
      { name: '恢复关闭标签', label: 'Ctrl+Shift+T', keys: ['ctrl', 'shift', 't'] },
      { name: '刷新页面', label: 'F5', keys: ['f5'] },
      { name: '全屏切换', label: 'F11', keys: ['f11'] },
      { name: '后退', label: 'Alt + ←', keys: ['alt', 'left'] },
      { name: '前进', label: 'Alt + →', keys: ['alt', 'right'] },
      { name: '下一标签', label: 'Ctrl + Tab', keys: ['ctrl', 'tab'] },
    ],
  },
];

export const ShortcutDeck: React.FC<Props> = ({ wsClient, onClose, onToast }) => {
  const runShortcut = (item: ShortcutDef) => {
    wsClient?.sendHotkey(item.keys);
    onToast(`已发送 ${item.name} (${item.label})`);
  };

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet-card" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <Sparkles size={18} color="#60a5fa" />
            <span>Windows 快捷键面板</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          {GROUPS.map((g) => (
            <div key={g.title}>
              <div className="section-label">{g.title}</div>
              <div className="shortcut-grid">
                {g.items.map((item) => (
                  <button
                    key={item.name}
                    className="shortcut-card"
                    onClick={() => runShortcut(item)}
                  >
                    <span className="shortcut-name">{item.name}</span>
                    <span className="shortcut-keys">{item.label}</span>
                  </button>
                ))}
              </div>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
};
