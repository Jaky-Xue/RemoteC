import React from 'react';
import {
  ArrowUpDown,
  Camera,
  ChevronUp,
  FolderOpen,
  Hand,
  HelpCircle,
  Keyboard,
  Menu,
  QrCode,
  Settings,
  Sliders,
  Sparkles,
  Volume2,
  VolumeX,
} from 'lucide-react';
import type { ActiveDrawer, SingleFingerAction } from '../types';

interface Props {
  collapsed: boolean;
  onToggleCollapse: () => void;
  singleFingerAction: SingleFingerAction;
  onToggleSingleFingerAction: () => void;
  activeDrawer: ActiveDrawer;
  onSelectDrawer: (d: ActiveDrawer) => void;
  audioState: 'off' | 'connecting' | 'playing' | 'error';
  onToggleAudio: () => void;
}

export const FloatingDock: React.FC<Props> = ({
  collapsed,
  onToggleCollapse,
  singleFingerAction,
  onToggleSingleFingerAction,
  activeDrawer,
  onSelectDrawer,
  audioState,
  onToggleAudio,
}) => {
  if (collapsed) {
    return (
      <button
        className="dock-collapsed-pill"
        onClick={onToggleCollapse}
        aria-label="展开工具栏"
        title="展开工具栏"
      >
        <Menu size={20} color="#e2e8f0" />
      </button>
    );
  }

  const toggleDrawer = (d: ActiveDrawer) => {
    onSelectDrawer(activeDrawer === d ? null : d);
  };

  return (
    <div className="dock-wrap">
      <div className="dock-bar">
        <button
          className={`dock-btn ${singleFingerAction === 'scroll' ? 'active' : ''}`}
          onClick={onToggleSingleFingerAction}
          title="切换单指滑动行为：左键拖拽 或 单指滚屏"
        >
          {singleFingerAction === 'scroll' ? <ArrowUpDown size={17} /> : <Hand size={17} />}
          <span>{singleFingerAction === 'scroll' ? '单指滚屏' : '单指拖拽'}</span>
        </button>

        <div className="dock-divider" />

        <button
          className={`dock-btn ${activeDrawer === 'keyboard' ? 'active' : ''}`}
          onClick={() => toggleDrawer('keyboard')}
          title="虚拟键盘与中文输入"
        >
          <Keyboard size={18} />
          <span>键盘</span>
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'shortcuts' ? 'active' : ''}`}
          onClick={() => toggleDrawer('shortcuts')}
          title="Windows 快捷键面板"
        >
          <Sparkles size={18} />
          <span>快捷键</span>
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'camera' ? 'active' : ''}`}
          onClick={() => toggleDrawer('camera')}
          title="一键打开电脑摄像头"
        >
          <Camera size={18} />
          <span>摄像头</span>
        </button>

        <button
          className={`dock-btn ${audioState === 'playing' ? 'audio-on' : ''}`}
          onClick={onToggleAudio}
          title="开启或关闭电脑音频回传"
        >
          {audioState === 'playing' ? <Volume2 size={18} /> : <VolumeX size={18} />}
          <span>{audioState === 'connecting' ? '连接中' : audioState === 'playing' ? '音频开' : '音频'}</span>
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'system' ? 'active' : ''}`}
          onClick={() => toggleDrawer('system')}
          title="系统、音量、剪贴板与电源控制"
        >
          <Sliders size={18} />
          <span>控制</span>
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'files' ? 'active' : ''}`}
          onClick={() => toggleDrawer('files')}
          title="文件互传"
        >
          <FolderOpen size={18} />
          <span>文件</span>
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'gestures' ? 'active' : ''}`}
          onClick={() => toggleDrawer('gestures')}
          title="iPad 手势速查"
        >
          <HelpCircle size={18} />
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'settings' ? 'active' : ''}`}
          onClick={() => toggleDrawer('settings')}
          title="画面与操作设置"
        >
          <Settings size={18} />
        </button>

        <button
          className={`dock-btn ${activeDrawer === 'connection' ? 'active' : ''}`}
          onClick={() => toggleDrawer('connection')}
          title="连接二维码与远程访问"
        >
          <QrCode size={18} />
        </button>

        <div className="dock-divider" />

        <button className="dock-btn" onClick={onToggleCollapse} title="收起工具栏（或三指轻点）">
          <ChevronUp size={18} />
        </button>
      </div>
    </div>
  );
};
