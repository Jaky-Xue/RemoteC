from __future__ import annotations

import os
import shutil
import string
from pathlib import Path
from typing import Any

from fastapi import APIRouter, Depends, File, Form, HTTPException, Query, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel

from .config import AppConfig


class MkdirReq(BaseModel):
    parent: str
    name: str


class RenameReq(BaseModel):
    path: str
    new_name: str


def _resolve_safe_path(raw_path: str, file_root: str) -> Path:
    if not raw_path:
        if file_root:
            return Path(file_root).resolve()
        return Path.home().resolve()

    p = Path(raw_path).resolve()
    if file_root:
        root = Path(file_root).resolve()
        try:
            p.relative_to(root)
        except ValueError:
            raise HTTPException(status_code=403, detail="路径超出允许访问的根目录范围")
    return p


def build_files_router(config: AppConfig, require_auth) -> APIRouter:
    router = APIRouter(prefix="/api/files", tags=["files"], dependencies=[Depends(require_auth)])

    def _ensure_enabled() -> None:
        if not config.allow_file_transfer:
            raise HTTPException(status_code=403, detail="服务端已禁用文件传输功能")

    @router.get("/roots")
    def list_roots() -> dict[str, Any]:
        _ensure_enabled()
        if config.file_root:
            root = Path(config.file_root).resolve()
            return {
                "restricted": True,
                "quick": [{"name": root.name or str(root), "path": str(root)}],
                "drives": [{"name": str(root), "path": str(root)}],
            }

        home = Path.home()
        quick: list[dict[str, str]] = []
        candidates = [
            ("桌面", home / "Desktop"),
            ("下载", home / "Downloads"),
            ("文档", home / "Documents"),
            ("图片", home / "Pictures"),
            ("用户目录", home),
        ]
        for label, p in candidates:
            if p.exists():
                quick.append({"name": label, "path": str(p.resolve())})

        drives: list[dict[str, str]] = []
        for letter in string.ascii_uppercase:
            d = Path(f"{letter}:\\")
            if d.exists():
                drives.append({"name": f"{letter}: 盘", "path": str(d)})
        return {"restricted": False, "quick": quick, "drives": drives}

    @router.get("/list")
    def list_dir(path: str = Query(default="")) -> dict[str, Any]:
        _ensure_enabled()
        target = _resolve_safe_path(path, config.file_root)
        if not target.exists() or not target.is_dir():
            raise HTTPException(status_code=404, detail="目录不存在")

        items: list[dict[str, Any]] = []
        try:
            with os.scandir(target) as it:
                for entry in it:
                    try:
                        stat = entry.stat(follow_symlinks=False)
                        is_dir = entry.is_dir(follow_symlinks=False)
                        items.append(
                            {
                                "name": entry.name,
                                "path": str(Path(entry.path)),
                                "is_dir": is_dir,
                                "size": 0 if is_dir else stat.st_size,
                                "mtime": int(stat.st_mtime),
                            }
                        )
                    except PermissionError:
                        continue
        except PermissionError:
            raise HTTPException(status_code=403, detail="无权访问该目录")

        items.sort(key=lambda x: (not x["is_dir"], x["name"].lower()))

        parent_path: str | None = None
        if target.parent != target:
            cand = target.parent
            if not config.file_root:
                parent_path = str(cand)
            else:
                try:
                    cand.relative_to(Path(config.file_root).resolve())
                    parent_path = str(cand)
                except ValueError:
                    parent_path = None

        return {
            "path": str(target),
            "parent": parent_path,
            "items": items,
        }

    @router.get("/download")
    def download_file(path: str = Query(...)):
        _ensure_enabled()
        target = _resolve_safe_path(path, config.file_root)
        if not target.exists() or not target.is_file():
            raise HTTPException(status_code=404, detail="文件不存在")
        return FileResponse(
            path=str(target),
            filename=target.name,
            media_type="application/octet-stream",
        )

    @router.post("/upload")
    async def upload_files(
        directory: str = Form(...),
        files: list[UploadFile] = File(...),
    ) -> dict[str, Any]:
        _ensure_enabled()
        target_dir = _resolve_safe_path(directory, config.file_root)
        if not target_dir.exists() or not target_dir.is_dir():
            raise HTTPException(status_code=404, detail="目标目录不存在")

        saved: list[str] = []
        for uf in files:
            safe_name = Path(uf.filename or "upload.bin").name
            if not safe_name or safe_name in {".", ".."}:
                safe_name = "upload.bin"
            dest = target_dir / safe_name
            # Avoid silently clobbering if duplicate name exists
            if dest.exists():
                stem, suffix = dest.stem, dest.suffix
                idx = 1
                while (target_dir / f"{stem} ({idx}){suffix}").exists():
                    idx += 1
                dest = target_dir / f"{stem} ({idx}){suffix}"

            with dest.open("wb") as out:
                while True:
                    chunk = await uf.read(1024 * 1024)
                    if not chunk:
                        break
                    out.write(chunk)
            await uf.close()
            saved.append(dest.name)

        return {"ok": True, "saved": saved, "directory": str(target_dir)}

    @router.post("/mkdir")
    def create_directory(req: MkdirReq) -> dict[str, Any]:
        _ensure_enabled()
        parent = _resolve_safe_path(req.parent, config.file_root)
        name = Path(req.name.strip()).name
        if not name or name in {".", ".."}:
            raise HTTPException(status_code=400, detail="文件夹名称无效")
        dest = parent / name
        dest.mkdir(parents=False, exist_ok=True)
        return {"ok": True, "path": str(dest)}

    @router.post("/rename")
    def rename_item(req: RenameReq) -> dict[str, Any]:
        _ensure_enabled()
        target = _resolve_safe_path(req.path, config.file_root)
        if not target.exists():
            raise HTTPException(status_code=404, detail="目标不存在")
        new_name = Path(req.new_name.strip()).name
        if not new_name or new_name in {".", ".."}:
            raise HTTPException(status_code=400, detail="新名称无效")
        dest = target.parent / new_name
        target.rename(dest)
        return {"ok": True, "path": str(dest)}

    @router.delete("/delete")
    def delete_item(path: str = Query(...)) -> dict[str, Any]:
        _ensure_enabled()
        target = _resolve_safe_path(path, config.file_root)
        if not target.exists():
            raise HTTPException(status_code=404, detail="目标不存在")
        # Never allow deleting a drive root or configured root
        if target.parent == target or (config.file_root and target == Path(config.file_root).resolve()):
            raise HTTPException(status_code=403, detail="不能删除根目录")
        if target.is_dir():
            shutil.rmtree(target)
        else:
            target.unlink()
        return {"ok": True}

    return router
