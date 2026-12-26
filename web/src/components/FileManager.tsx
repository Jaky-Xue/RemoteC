import React, { useEffect, useRef, useState } from 'react';
import {
  ArrowUp,
  Download,
  File as FileIcon,
  Folder,
  FolderOpen,
  FolderPlus,
  HardDrive,
  RefreshCw,
  Trash2,
  Upload,
  X,
} from 'lucide-react';
import { api } from '../lib/api';
import type { FileEntry, FileRootsResponse } from '../types';

interface Props {
  onClose: () => void;
  onToast: (msg: string) => void;
}

function formatSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 ** 3) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / 1024 ** 3).toFixed(2)} GB`;
}

export const FileManager: React.FC<Props> = ({ onClose, onToast }) => {
  const [roots, setRoots] = useState<FileRootsResponse | null>(null);
  const [currentPath, setCurrentPath] = useState('');
  const [parentPath, setParentPath] = useState<string | null>(null);
  const [items, setItems] = useState<FileEntry[]>([]);
  const [loading, setLoading] = useState(false);
  const [uploading, setUploading] = useState(false);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  const loadDir = async (path: string) => {
    setLoading(true);
    try {
      const res = await api.listFiles(path);
      setCurrentPath(res.path);
      setParentPath(res.parent);
      setItems(res.items);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '加载目录失败');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    api
      .listFileRoots()
      .then((r) => {
        setRoots(r);
        const start = r.quick[0]?.path || r.drives[0]?.path || '';
        loadDir(start);
      })
      .catch((err) => onToast(err instanceof Error ? err.message : '无法加载文件列表'));
  }, []);

  const handleUpload = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const files = e.target.files;
    if (!files || files.length === 0 || !currentPath) return;
    setUploading(true);
    try {
      const res = await api.uploadFiles(currentPath, files);
      onToast(`已上传 ${res.saved.length} 个文件到电脑`);
      await loadDir(currentPath);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '上传失败');
    } finally {
      setUploading(false);
      e.target.value = '';
    }
  };

  const handleMkdir = async () => {
    if (!currentPath) return;
    const name = window.prompt('输入新建文件夹名称：');
    if (!name || !name.trim()) return;
    try {
      await api.mkdir(currentPath, name.trim());
      onToast('已创建文件夹');
      await loadDir(currentPath);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '创建失败');
    }
  };

  const handleDelete = async (entry: FileEntry) => {
    const tip = entry.is_dir
      ? `确定要永久删除文件夹「${entry.name}」及其所有内容吗？`
      : `确定要永久删除文件「${entry.name}」吗？`;
    if (!window.confirm(tip)) return;
    try {
      await api.deleteFile(entry.path);
      onToast(`已删除 ${entry.name}`);
      await loadDir(currentPath);
    } catch (err) {
      onToast(err instanceof Error ? err.message : '删除失败');
    }
  };

  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <div className="sheet-card" onClick={(e) => e.stopPropagation()}>
        <div className="sheet-header">
          <div className="sheet-title">
            <FolderOpen size={18} color="#60a5fa" />
            <span>双向文件互传</span>
          </div>
          <button className="icon-close-btn" onClick={onClose}>
            <X size={18} />
          </button>
        </div>

        <div className="sheet-body">
          {roots && (
            <div className="file-toolbar">
              {roots.quick.map((q) => (
                <button key={q.path} className="pill-btn" onClick={() => loadDir(q.path)}>
                  {q.name}
                </button>
              ))}
              {roots.drives.map((d) => (
                <button key={d.path} className="pill-btn" onClick={() => loadDir(d.path)}>
                  <HardDrive size={14} /> {d.name}
                </button>
              ))}
            </div>
          )}

          <div className="file-toolbar">
            <button
              className="pill-btn"
              disabled={!parentPath}
              onClick={() => parentPath && loadDir(parentPath)}
            >
              <ArrowUp size={15} /> 上一级
            </button>

            <button
              className="pill-btn active"
              disabled={uploading || !currentPath}
              onClick={() => fileInputRef.current?.click()}
            >
              <Upload size={15} /> {uploading ? '上传中...' : '从 iPad 上传'}
            </button>
            <input
              ref={fileInputRef}
              type="file"
              multiple
              style={{ display: 'none' }}
              onChange={handleUpload}
            />

            <button className="pill-btn" onClick={handleMkdir}>
              <FolderPlus size={15} /> 新建文件夹
            </button>

            <button className="pill-btn" onClick={() => loadDir(currentPath)}>
              <RefreshCw size={15} />
            </button>
          </div>

          <div className="file-path-bar">{currentPath || '加载中...'}</div>

          {loading ? (
            <div style={{ padding: '24px 0', textAlign: 'center', color: 'var(--text-muted)' }}>
              正在读取目录...
            </div>
          ) : items.length === 0 ? (
            <div style={{ padding: '24px 0', textAlign: 'center', color: 'var(--text-muted)' }}>
              当前文件夹为空
            </div>
          ) : (
            <div className="file-list">
              {items.map((item) => (
                <div key={item.path} className="file-item">
                  {item.is_dir ? (
                    <Folder size={20} color="#60a5fa" style={{ flexShrink: 0 }} />
                  ) : (
                    <FileIcon size={20} color="#cbd5e1" style={{ flexShrink: 0 }} />
                  )}

                  <div
                    className="file-meta"
                    style={{ cursor: item.is_dir ? 'pointer' : 'default' }}
                    onClick={() => item.is_dir && loadDir(item.path)}
                  >
                    <div className="file-name">{item.name}</div>
                    <div className="file-sub">
                      {item.is_dir ? '文件夹' : formatSize(item.size)} ·{' '}
                      {new Date(item.mtime * 1000).toLocaleString('zh-CN', {
                        month: '2-digit',
                        day: '2-digit',
                        hour: '2-digit',
                        minute: '2-digit',
                      })}
                    </div>
                  </div>

                  <div className="file-actions">
                    {!item.is_dir && (
                      <a
                        className="mini-icon-btn"
                        href={api.getDownloadUrl(item.path)}
                        download={item.name}
                        title="下载到 iPad"
                      >
                        <Download size={16} color="#93c5fd" />
                      </a>
                    )}
                    <button
                      className="mini-icon-btn danger"
                      onClick={() => handleDelete(item)}
                      title="删除"
                    >
                      <Trash2 size={16} />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      </div>
    </div>
  );
};
