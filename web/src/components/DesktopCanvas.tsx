import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Maximize2 } from 'lucide-react';
import type { SingleFingerAction } from '../types';
import type { RemoteWsClient, VideoFramePayload } from '../lib/wsClient';

interface Ripple {
  id: number;
  x: number;
  y: number;
  kind: 'left' | 'right';
}

interface Props {
  wsClient: RemoteWsClient | null;
  monitor: number;
  naturalScroll: boolean;
  scrollSensitivity: number;
  singleFingerAction: SingleFingerAction;
  onToggleDock: () => void;
  onToast: (msg: string) => void;
  frameRef: React.MutableRefObject<((frame: VideoFramePayload) => void) | null>;
}

export const DesktopCanvas: React.FC<Props> = ({
  wsClient,
  monitor,
  naturalScroll,
  scrollSensitivity,
  singleFingerAction,
  onToggleDock,
  onToast,
  frameRef,
}) => {
  const stageRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const ctxRef = useRef<CanvasRenderingContext2D | null>(null);

  const [canvasCssSize, setCanvasCssSize] = useState<{ w: number; h: number }>({ w: 0, h: 0 });
  const [zoom, setZoom] = useState(1);
  const [pan, setPan] = useState<{ x: number; y: number }>({ x: 0, y: 0 });
  const [ripples, setRipples] = useState<Ripple[]>([]);
  const [holdIndicator, setHoldIndicator] = useState<{ x: number; y: number } | null>(null);

  const frameSizeRef = useRef<{ w: number; h: number }>({ w: 16, h: 9 });
  const zoomRef = useRef(1);
  const panRef = useRef({ x: 0, y: 0 });
  zoomRef.current = zoom;
  panRef.current = pan;

  // Sub-pixel wheel accumulator + momentum inertia
  const wheelAccRef = useRef({ dx: 0, dy: 0, vx: 0, vy: 0, rafId: 0 as number });

  const stopInertia = useCallback(() => {
    if (wheelAccRef.current.rafId) {
      cancelAnimationFrame(wheelAccRef.current.rafId);
      wheelAccRef.current.rafId = 0;
    }
    wheelAccRef.current.vx = 0;
    wheelAccRef.current.vy = 0;
  }, []);

  const emitWheelDelta = useCallback(
    (deltaX: number, deltaY: number) => {
      if (!wsClient) return;
      const acc = wheelAccRef.current;
      acc.dx += deltaX;
      acc.dy += deltaY;
      const sendX = Math.abs(acc.dx) >= 4 ? Math.trunc(acc.dx) : 0;
      const sendY = Math.abs(acc.dy) >= 4 ? Math.trunc(acc.dy) : 0;
      if (sendX !== 0 || sendY !== 0) {
        acc.dx -= sendX;
        acc.dy -= sendY;
        wsClient.mouseWheel(sendX, sendY);
      }
    },
    [wsClient]
  );

  const startScrollInertia = useCallback(() => {
    const acc = wheelAccRef.current;
    if (Math.hypot(acc.vx, acc.vy) < 12) return;
    const step = () => {
      acc.vx *= 0.88;
      acc.vy *= 0.88;
      if (Math.hypot(acc.vx, acc.vy) < 6) {
        acc.rafId = 0;
        return;
      }
      emitWheelDelta(acc.vx, acc.vy);
      acc.rafId = requestAnimationFrame(step);
    };
    acc.rafId = requestAnimationFrame(step);
  }, [emitWheelDelta]);

  useEffect(() => () => stopInertia(), [stopInertia]);

  const addRipple = useCallback((x: number, y: number, kind: 'left' | 'right' = 'left') => {
    const id = Date.now() + Math.random();
    setRipples((prev) => [...prev.slice(-3), { id, x, y, kind }]);
    window.setTimeout(() => {
      setRipples((prev) => prev.filter((r) => r.id !== id));
    }, 360);
  }, []);

  const recomputeCanvasLayout = useCallback(() => {
    const stage = stageRef.current;
    if (!stage) return;
    const cs = window.getComputedStyle(stage);
    const padX = (parseFloat(cs.paddingLeft) || 0) + (parseFloat(cs.paddingRight) || 0);
    const padY = (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0);
    const sw = Math.max(1, stage.clientWidth - padX);
    const sh = Math.max(1, stage.clientHeight - padY);
    const { w: fw, h: fh } = frameSizeRef.current;
    if (!fw || !fh) return;

    const scale = Math.min(sw / fw, sh / fh);
    setCanvasCssSize({
      w: Math.max(1, Math.floor(fw * scale)),
      h: Math.max(1, Math.floor(fh * scale)),
    });
  }, []);

  useEffect(() => {
    const onResize = () => recomputeCanvasLayout();
    window.addEventListener('resize', onResize);
    window.addEventListener('orientationchange', onResize);
    window.visualViewport?.addEventListener('resize', onResize);

    let ro: ResizeObserver | null = null;
    if (stageRef.current && typeof ResizeObserver !== 'undefined') {
      ro = new ResizeObserver(() => recomputeCanvasLayout());
      ro.observe(stageRef.current);
    }

    recomputeCanvasLayout();
    return () => {
      window.removeEventListener('resize', onResize);
      window.removeEventListener('orientationchange', onResize);
      window.visualViewport?.removeEventListener('resize', onResize);
      ro?.disconnect();
    };
  }, [recomputeCanvasLayout]);

  // Immediate zero-delay GPU canvas presentation upon VideoDecoder output
  // (bypasses iOS Safari's 60Hz requestAnimationFrame cap to unlock true 60-120FPS & save up to 16ms!)
  useEffect(() => {
    frameRef.current = (frame: VideoFramePayload) => {
      const canvas = canvasRef.current;
      const closeSource = () => {
        frame.bitmap?.close();
        frame.videoFrame?.close();
      };
      if (!canvas) {
        closeSource();
        return;
      }

      if (canvas.width !== frame.fullWidth || canvas.height !== frame.fullHeight) {
        canvas.width = frame.fullWidth;
        canvas.height = frame.fullHeight;
        frameSizeRef.current = { w: frame.fullWidth, h: frame.fullHeight };
        ctxRef.current = canvas.getContext('2d', { alpha: false, desynchronized: true });
        recomputeCanvasLayout();
      }

      const ctx =
        ctxRef.current ||
        (ctxRef.current = canvas.getContext('2d', { alpha: false, desynchronized: true }));

      if (ctx) {
        if (frame.kind === 'videoframe' && frame.videoFrame) {
          ctx.drawImage(frame.videoFrame, 0, 0, canvas.width, canvas.height);
        } else if (frame.bitmap) {
          if (frame.isPartial) {
            ctx.drawImage(frame.bitmap, frame.x, frame.y, frame.width, frame.height);
          } else {
            ctx.drawImage(frame.bitmap, 0, 0, canvas.width, canvas.height);
          }
        }
      }
      closeSource();
    };

    return () => {
      frameRef.current = null;
    };
  }, [frameRef, recomputeCanvasLayout]);

  const clientToNorm = useCallback((clientX: number, clientY: number) => {
    const canvas = canvasRef.current;
    if (!canvas) return null;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return null;
    const nx = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
    const ny = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
    return { nx, ny };
  }, []);

  const clampPan = useCallback((nx: number, ny: number, z: number) => {
    if (z <= 1.01) return { x: 0, y: 0 };
    const stage = stageRef.current;
    if (!stage) return { x: nx, y: ny };
    const maxX = (stage.clientWidth * (z - 1)) / 2 + 100;
    const maxY = (stage.clientHeight * (z - 1)) / 2 + 100;
    return {
      x: Math.max(-maxX, Math.min(maxX, nx)),
      y: Math.max(-maxY, Math.min(maxY, ny)),
    };
  }, []);

  // ---------- Complete iPad Direct-Touch Gesture Engine ----------
  const touchStateRef = useRef({
    fingers: 0,
    maxFingers: 0,
    startTime: 0,
    startX: 0,
    startY: 0,
    lastX: 0,
    lastY: 0,
    moved: false,
    draggingLeft: false,
    scrollingOneFinger: false,
    longPressFired: false,
    holdVisualTimer: null as number | null,
    longPressTimer: null as number | null,
    lastMoveSentAt: 0,
    // Double-tap anchor snapping (Windows SM_CXDOUBLECLK is only 4x4 px, so snap 2nd tap to exact 1st tap pixel!)
    lastTapTime: 0,
    lastTapX: 0,
    lastTapY: 0,
    lastTapNorm: null as { nx: number; ny: number } | null,
    snappedDoubleTap: false,
    // 2-finger pinch / scroll / pan
    pinchStartDist: 0,
    pinchLastDist: 0,
    twoStartMidX: 0,
    twoStartMidY: 0,
    twoLastMidX: 0,
    twoLastMidY: 0,
    twoMoved: false,
    isPinchZooming: false,
    isTwoFingerScrolling: false,
    didScroll: false,
    // 3-finger shortcuts
    threeStartX: 0,
    threeStartY: 0,
    threeLastX: 0,
    threeLastY: 0,
    threeActionFired: false,
  });

  const clearHoldTimers = useCallback(() => {
    const st = touchStateRef.current;
    if (st.holdVisualTimer !== null) {
      window.clearTimeout(st.holdVisualTimer);
      st.holdVisualTimer = null;
    }
    if (st.longPressTimer !== null) {
      window.clearTimeout(st.longPressTimer);
      st.longPressTimer = null;
    }
    setHoldIndicator(null);
  }, []);

  const handleTouchStart = (e: React.TouchEvent) => {
    if (!wsClient) return;
    stopInertia();
    clearHoldTimers();

    const st = touchStateRef.current;
    const count = e.touches.length;
    st.fingers = count;
    st.maxFingers = Math.max(st.maxFingers, count);

    if (count === 1) {
      const t = e.touches[0];
      const now = performance.now();
      st.maxFingers = 1;
      st.startTime = now;
      st.startX = t.clientX;
      st.startY = t.clientY;
      st.lastX = t.clientX;
      st.lastY = t.clientY;
      st.moved = false;
      st.draggingLeft = false;
      st.scrollingOneFinger = false;
      st.longPressFired = false;
      st.isPinchZooming = false;
      st.isTwoFingerScrolling = false;
      st.twoMoved = false;
      st.didScroll = false;
      st.threeActionFired = false;

      // If this 2nd tap lands within 420ms & 44px of the 1st tap, keep cursor snapped to exact 1st-tap pixel!
      const isDoubleTapCandidate =
        st.lastTapNorm !== null &&
        now - st.lastTapTime <= 420 &&
        Math.hypot(t.clientX - st.lastTapX, t.clientY - st.lastTapY) <= 44;
      st.snappedDoubleTap = isDoubleTapCandidate;

      if (isDoubleTapCandidate && st.lastTapNorm) {
        wsClient.moveAbs(st.lastTapNorm.nx, st.lastTapNorm.ny, monitor);
      } else {
        const norm = clientToNorm(t.clientX, t.clientY);
        if (norm) {
          wsClient.moveAbs(norm.nx, norm.ny, monitor);
        }
      }

      // Show hold progress ring after 120ms, fire Right Click at 380ms
      st.holdVisualTimer = window.setTimeout(() => {
        if (!st.moved && st.fingers === 1 && !st.draggingLeft) {
          const sRect = stageRef.current?.getBoundingClientRect();
          if (sRect) {
            setHoldIndicator({
              x: st.startX - sRect.left,
              y: st.startY - sRect.top,
            });
          }
        }
      }, 120);

      st.longPressTimer = window.setTimeout(() => {
        if (!st.moved && st.fingers === 1 && !st.draggingLeft) {
          st.longPressFired = true;
          setHoldIndicator(null);
          const pos = clientToNorm(st.startX, st.startY);
          if (pos) {
            wsClient.mouseButton('right', 'click', { ...pos, monitor });
            const sRect = stageRef.current?.getBoundingClientRect();
            if (sRect) {
              addRipple(st.startX - sRect.left, st.startY - sRect.top, 'right');
            }
          }
        }
      }, 380);
    } else if (count === 2) {
      if (st.draggingLeft) {
        wsClient.mouseButton('left', 'up');
        st.draggingLeft = false;
      }
      const t0 = e.touches[0];
      const t1 = e.touches[1];
      const midX = (t0.clientX + t1.clientX) / 2;
      const midY = (t0.clientY + t1.clientY) / 2;
      const dist = Math.hypot(t1.clientX - t0.clientX, t1.clientY - t0.clientY);
      st.startTime = performance.now();
      st.pinchStartDist = dist;
      st.pinchLastDist = dist;
      st.twoStartMidX = midX;
      st.twoStartMidY = midY;
      st.twoLastMidX = midX;
      st.twoLastMidY = midY;
      st.twoMoved = false;
      st.isPinchZooming = false;
      st.isTwoFingerScrolling = false;
      st.didScroll = false;

      // Move Windows pointer to midpoint so wheel events target the window under fingers
      const midNorm = clientToNorm(midX, midY);
      if (midNorm) {
        wsClient.moveAbs(midNorm.nx, midNorm.ny, monitor);
      }
    } else if (count >= 3) {
      if (st.draggingLeft) {
        wsClient.mouseButton('left', 'up');
        st.draggingLeft = false;
      }
      const avgX = (e.touches[0].clientX + e.touches[1].clientX + e.touches[2].clientX) / 3;
      const avgY = (e.touches[0].clientY + e.touches[1].clientY + e.touches[2].clientY) / 3;
      st.startTime = performance.now();
      st.threeStartX = avgX;
      st.threeStartY = avgY;
      st.threeLastX = avgX;
      st.threeLastY = avgY;
      st.threeActionFired = false;
    }
  };

  const handleTouchMove = (e: React.TouchEvent) => {
    if (!wsClient) return;
    const st = touchStateRef.current;

    if (e.touches.length === 1 && st.maxFingers === 1) {
      const t = e.touches[0];
      const dx = t.clientX - st.lastX;
      const dy = t.clientY - st.lastY;
      st.lastX = t.clientX;
      st.lastY = t.clientY;

      const dist = Math.hypot(t.clientX - st.startX, t.clientY - st.startY);
      if (dist > 11) {
        if (!st.moved) {
          st.moved = true;
          clearHoldTimers();
          if (!st.longPressFired) {
            if (singleFingerAction === 'scroll') {
              st.scrollingOneFinger = true;
            } else {
              const startNorm = clientToNorm(st.startX, st.startY);
              if (startNorm) {
                wsClient.mouseButton('left', 'down', { ...startNorm, monitor });
                st.draggingLeft = true;
              }
            }
          }
        }

        if (st.scrollingOneFinger) {
          // Natural scroll (dir=1): finger UP (dy<0) -> negative WHEEL (scroll down, content follows finger)
          // finger LEFT (dx<0) -> positive HWHEEL (scroll right, content follows finger)
          const dir = naturalScroll ? 1 : -1;
          const wy = dy * 6.8 * scrollSensitivity * dir;
          const wx = -dx * 6.8 * scrollSensitivity * dir;
          wheelAccRef.current.vx = wx;
          wheelAccRef.current.vy = wy;
          st.didScroll = true;
          emitWheelDelta(wx, wy);
        } else if (st.draggingLeft) {
          const now = performance.now();
          if (now - st.lastMoveSentAt >= 8) {
            st.lastMoveSentAt = now;
            const norm = clientToNorm(t.clientX, t.clientY);
            if (norm) {
              wsClient.moveAbs(norm.nx, norm.ny, monitor);
            }
          }
        }
      }
    } else if (e.touches.length === 2 && st.maxFingers === 2) {
      const t0 = e.touches[0];
      const t1 = e.touches[1];
      const dist = Math.hypot(t1.clientX - t0.clientX, t1.clientY - t0.clientY);
      const midX = (t0.clientX + t1.clientX) / 2;
      const midY = (t0.clientY + t1.clientY) / 2;
      const dMidX = midX - st.twoLastMidX;
      const dMidY = midY - st.twoLastMidY;
      const stepPinchRatio = dist / Math.max(10, st.pinchLastDist);
      st.twoLastMidX = midX;
      st.twoLastMidY = midY;
      st.pinchLastDist = dist;

      const totalMidMove = Math.hypot(midX - st.twoStartMidX, midY - st.twoStartMidY);
      const totalPinchDelta = Math.abs(dist - st.pinchStartDist);
      if (totalMidMove > 10 || totalPinchDelta > 14) {
        st.twoMoved = true;
      }

      // Lock 2-finger gesture intent cleanly:
      // - Parallel 2-finger movement locks into Scroll (never accidentally zooms while scrolling!)
      // - Intentional spread/pinch (>38px) locks into Pinch-to-Zoom around finger midpoint
      if (!st.isPinchZooming && !st.isTwoFingerScrolling) {
        if (zoomRef.current <= 1.05 && totalMidMove > 18 && totalPinchDelta < 34) {
          st.isTwoFingerScrolling = true;
        } else if (totalPinchDelta >= 38) {
          st.isPinchZooming = true;
        }
      }

      if (st.isPinchZooming) {
        const stage = stageRef.current;
        const prevZ = zoomRef.current;
        const nextZ = Math.max(1, Math.min(4.0, prevZ * stepPinchRatio));
        if (stage) {
          const sRect = stage.getBoundingClientRect();
          const cx = sRect.left + sRect.width / 2;
          const cy = sRect.top + sRect.height / 2;
          const offsetX = midX - cx;
          const offsetY = midY - cy;
          const ratio = nextZ / prevZ;
          const nextPan = clampPan(
            offsetX - (offsetX - panRef.current.x) * ratio + dMidX,
            offsetY - (offsetY - panRef.current.y) * ratio + dMidY,
            nextZ
          );
          setZoom(nextZ);
          setPan(nextPan);
        }
      } else if (zoomRef.current > 1.05) {
        // When zoomed in, 2-finger drag pans the zoomed viewport
        setPan((prev) => clampPan(prev.x + dMidX, prev.y + dMidY, zoomRef.current));
      } else {
        // At 1.0x view, 2-finger slide scrolls Windows smoothly (content follows fingers when naturalScroll=true)
        const dir = naturalScroll ? 1 : -1;
        const wy = dMidY * 6.8 * scrollSensitivity * dir;
        const wx = -dMidX * 6.8 * scrollSensitivity * dir;
        wheelAccRef.current.vx = Math.max(-180, Math.min(180, wx));
        wheelAccRef.current.vy = Math.max(-180, Math.min(180, wy));
        st.didScroll = true;
        emitWheelDelta(wx, wy);
      }
    } else if (e.touches.length >= 3 && !st.threeActionFired) {
      const avgX = (e.touches[0].clientX + e.touches[1].clientX + e.touches[2].clientX) / 3;
      const avgY = (e.touches[0].clientY + e.touches[1].clientY + e.touches[2].clientY) / 3;
      const totalDx = avgX - st.threeStartX;
      const totalDy = avgY - st.threeStartY;
      st.threeLastX = avgX;
      st.threeLastY = avgY;

      // Trigger 3-finger directional Windows gesture once displacement > 52px
      if (Math.hypot(totalDx, totalDy) > 52) {
        st.threeActionFired = true;
        if (Math.abs(totalDy) >= Math.abs(totalDx)) {
          if (totalDy < 0) {
            wsClient.sendHotkey(['win', 'tab']);
            onToast('三指上滑 · 任务视图 (Win+Tab)');
          } else {
            wsClient.sendHotkey(['win', 'd']);
            onToast('三指下滑 · 显示桌面 (Win+D)');
          }
        } else {
          if (totalDx > 0) {
            wsClient.sendHotkey(['alt', 'left']);
            onToast('三指右滑 · 后退 (Alt+←)');
          } else {
            wsClient.sendHotkey(['alt', 'right']);
            onToast('三指左滑 · 前进 (Alt+→)');
          }
        }
      }
    }
  };

  const handleTouchEnd = (e: React.TouchEvent) => {
    if (!wsClient) return;
    const st = touchStateRef.current;
    clearHoldTimers();

    if (e.touches.length === 0) {
      const elapsed = performance.now() - st.startTime;

      // Auto-snap back to crisp 1.0x if user pinched nearly all the way out
      if (st.isPinchZooming && zoomRef.current < 1.06) {
        setZoom(1);
        setPan({ x: 0, y: 0 });
      }

      if (st.draggingLeft) {
        wsClient.mouseButton('left', 'up');
        st.draggingLeft = false;
      } else if (st.didScroll) {
        startScrollInertia();
      } else if (st.maxFingers >= 3 && !st.threeActionFired && elapsed < 300) {
        // 3-finger tap -> toggle floating dock visibility
        onToggleDock();
      } else if (st.maxFingers === 2 && !st.twoMoved && elapsed < 280) {
        // Instant 2-finger tap -> Right click!
        const pos = clientToNorm(st.twoStartMidX, st.twoStartMidY);
        if (pos) {
          wsClient.mouseButton('right', 'click', { ...pos, monitor });
          const sRect = stageRef.current?.getBoundingClientRect();
          if (sRect) {
            addRipple(st.twoStartMidX - sRect.left, st.twoStartMidY - sRect.top, 'right');
          }
        }
      } else if (st.maxFingers === 1 && !st.moved && !st.longPressFired) {
        // Zero-delay instant left click; snap 2nd tap to exact 1st-tap pixel so Windows 11 always opens icons!
        const tapNow = performance.now();
        if (st.snappedDoubleTap && st.lastTapNorm) {
          wsClient.mouseButton('left', 'click', { ...st.lastTapNorm, monitor });
          // Reset double-tap anchor after firing (allow next tap to start fresh)
          st.lastTapTime = 0;
          st.lastTapNorm = null;
          st.snappedDoubleTap = false;
          const sRect = stageRef.current?.getBoundingClientRect();
          if (sRect) {
            addRipple(st.lastTapX - sRect.left, st.lastTapY - sRect.top, 'left');
          }
        } else {
          const pos = clientToNorm(st.startX, st.startY);
          if (pos) {
            wsClient.mouseButton('left', 'click', { ...pos, monitor });
            st.lastTapTime = tapNow;
            st.lastTapX = st.startX;
            st.lastTapY = st.startY;
            st.lastTapNorm = pos;
            const sRect = stageRef.current?.getBoundingClientRect();
            if (sRect) {
              addRipple(st.startX - sRect.left, st.startY - sRect.top, 'left');
            }
          }
        }
      }

      st.fingers = 0;
      st.maxFingers = 0;
      st.scrollingOneFinger = false;
      st.didScroll = false;
    }
  };

  // External mouse / Apple Pencil native passthrough
  const handlePointerMove = (e: React.PointerEvent) => {
    if (e.pointerType === 'touch' || !wsClient) return;
    const now = performance.now();
    if (now - touchStateRef.current.lastMoveSentAt < 8) return;
    touchStateRef.current.lastMoveSentAt = now;
    const pos = clientToNorm(e.clientX, e.clientY);
    if (pos) wsClient.moveAbs(pos.nx, pos.ny, monitor);
  };

  const handlePointerDown = (e: React.PointerEvent) => {
    if (e.pointerType === 'touch' || !wsClient) return;
    e.preventDefault();
    const pos = clientToNorm(e.clientX, e.clientY);
    if (!pos) return;
    const btn = e.button === 2 ? 'right' : e.button === 1 ? 'middle' : 'left';
    wsClient.mouseButton(btn, 'down', { ...pos, monitor });
  };

  const handlePointerUp = (e: React.PointerEvent) => {
    if (e.pointerType === 'touch' || !wsClient) return;
    e.preventDefault();
    const pos = clientToNorm(e.clientX, e.clientY);
    const btn = e.button === 2 ? 'right' : e.button === 1 ? 'middle' : 'left';
    wsClient.mouseButton(btn, 'up', pos ? { ...pos, monitor } : undefined);
  };

  const handleWheel = (e: React.WheelEvent) => {
    if (!wsClient) return;
    e.preventDefault();
    wsClient.mouseWheel(e.deltaX * 2.0, -e.deltaY * 2.0);
  };

  return (
    <div
      ref={stageRef}
      className="desktop-stage"
      onContextMenu={(e) => e.preventDefault()}
      onTouchStart={handleTouchStart}
      onTouchMove={handleTouchMove}
      onTouchEnd={handleTouchEnd}
      onTouchCancel={handleTouchEnd}
      onPointerMove={handlePointerMove}
      onPointerDown={handlePointerDown}
      onPointerUp={handlePointerUp}
      onWheel={handleWheel}
    >
      <canvas
        ref={canvasRef}
        className="desktop-canvas"
        style={{
          width: canvasCssSize.w ? `${canvasCssSize.w}px` : '100%',
          height: canvasCssSize.h ? `${canvasCssSize.h}px` : '100%',
          transform: `translate3d(${pan.x}px, ${pan.y}px, 0) scale(${zoom})`,
        }}
      />

      {holdIndicator && (
        <svg
          className="hold-ring"
          style={{ left: `${holdIndicator.x}px`, top: `${holdIndicator.y}px` }}
          viewBox="0 0 56 56"
        >
          <circle className="track" cx="28" cy="28" r="22" />
          <circle className="progress" cx="28" cy="28" r="22" />
        </svg>
      )}

      {ripples.map((r) => (
        <div
          key={r.id}
          className={`tap-ripple ${r.kind}`}
          style={{ left: `${r.x}px`, top: `${r.y}px` }}
        />
      ))}

      {zoom > 1.05 && (
        <button
          className="zoom-reset-pill"
          onClick={() => {
            setZoom(1);
            setPan({ x: 0, y: 0 });
          }}
        >
          <Maximize2 size={14} />
          <span>{zoom.toFixed(1)}x · 复原</span>
        </button>
      )}
    </div>
  );
};
