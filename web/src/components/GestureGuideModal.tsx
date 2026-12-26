import React from 'react';
import { HelpCircle, X } from 'lucide-react';

interface Props {
  onClose: () => void;
}

const GESTURES = [
  {
    group: '单指手势（点按与拖拽）',
    items: [
      { tag: '单指轻点', title: '鼠标左键单击', sub: '零延迟即时点击' },
      { tag: '单指快速双击', title: '鼠标左键双击', sub: '打开文件、应用或选中词语' },
      {
        tag: '单指拖动',
        title: '左键拖拽 / 单指滚屏',
        sub: '默认拖窗口与框选；点顶部「单指滚屏」可切换单手滑网页',
      },
      { tag: '单指长按 (0.38秒)', title: '鼠标右键', sub: '按住出现橙色进度环后触发，单手友好' },
    ],
  },
  {
    group: '双指手势（右键、滚动与缩放）',
    items: [
      { tag: '双指轻点', title: '极速鼠标右键', sub: '无需等待，瞬间弹出右键菜单' },
      { tag: '双指上下 / 左右滑', title: '滚动页面 / 平移视野', sub: '1.0x 时带惯性滚动网页；放大后用于移动局部视野' },
      { tag: '双指张开 / 捏合', title: '画面放大 / 缩小 (1x~4x)', sub: '以双指中心为焦点精准放大，方便点按小按钮' },
    ],
  },
  {
    group: '三指手势（系统快捷）',
    items: [
      { tag: '三指轻点', title: '隐藏 / 显示顶部工具栏', sub: '一键沉浸全屏，不遮挡顶部标签页' },
      { tag: '三指上滑', title: '任务视图 (Win + Tab)', sub: '查看并切换所有已打开窗口' },
      { tag: '三指下滑', title: '显示桌面 (Win + D)', sub: '一键返回 Windows 桌面' },
      { tag: '三指右滑 / 左滑', title: '后退 / 前进 (Alt + ←/→)', sub: '浏览器与文件夹快速翻页' },
    ],
  },
];

export const GestureGuideModal: React.FC<Props> = ({ onClose }) => {
  return (
    <div className="sheet-backdrop center" onClick={onClose}>
      <div className="sheet-card compact" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <HelpCircle size={18} color="#60a5fa" />
            <span>iPad 触控手势指南</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          {GESTURES.map((g) => (
            <div key={g.group}>
              <div className="section-label">{g.group}</div>
              <div className="gesture-list">
                {g.items.map((item) => (
                  <div key={item.tag} className="gesture-row">
                    <div className="gesture-tag">{item.tag}</div>
                    <div className="gesture-desc">
                      <div style={{ fontWeight: 600 }}>{item.title}</div>
                      <div className="gesture-sub">{item.sub}</div>
                    </div>
                  </div>
                ))}
              </div>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
};
