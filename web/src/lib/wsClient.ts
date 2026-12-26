import type { DesktopState, MonitorInfo, StreamSettings, StreamStats } from '../types';

export interface VideoFramePayload {
  kind: 'bitmap' | 'videoframe';
  bitmap?: ImageBitmap;
  videoFrame?: VideoFrame;
  monitor: number;
  fullWidth: number;
  fullHeight: number;
  x: number;
  y: number;
  width: number;
  height: number;
  isPartial: boolean;
}

export interface WsCallbacks {
  onStatus: (status: 'connecting' | 'connected' | 'disconnected' | 'unauthorized') => void;
  onHello: (
    deviceName: string,
    monitors: MonitorInfo[],
    stream: StreamSettings,
    desktopState?: DesktopState
  ) => void;
  onMonitors: (monitors: MonitorInfo[]) => void;
  onDesktopState: (state: DesktopState) => void;
  onFrame: (frame: VideoFramePayload) => void;
  onClipboardChanged: (text: string) => void;
  onStats: (stats: StreamStats) => void;
}

function b64ToBytes(b64: string): Uint8Array {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

export class RemoteWsClient {
  private token: string;
  private cb: WsCallbacks;
  private ws: WebSocket | null = null;
  private inputWs: WebSocket | null = null;
  private closedManually = false;
  private reconnectTimer: number | null = null;
  private inputReconnectTimer: number | null = null;
  private pingTimer: number | null = null;
  private statsTimer: number | null = null;

  private framesInWindow = 0;
  private bytesInWindow = 0;
  private lastRttMs = 0;
  private lastW = 0;
  private lastH = 0;
  private activeCodec: 'H.264' | 'JPEG' = 'JPEG';
  private decodeChain: Promise<void> = Promise.resolve();

  // Apple Safari / Chrome Hardware WebCodecs H.264 AVCC Decoder
  private decoder: VideoDecoder | null = null;
  private lastCodec = 'avc1.4D0432';
  private lastAvccB64: string | undefined = undefined;
  private needKeyFrame = true;
  private h264ErrorCount = 0;
  private h264FallbackTriggered = false;

  constructor(token: string, callbacks: WsCallbacks) {
    this.token = token;
    this.cb = callbacks;
  }

  public connect(): void {
    this.closedManually = false;
    this.openControlSocket();
    this.openInputSocket();
  }

  public disconnect(): void {
    this.closedManually = true;
    this.clearTimers();
    this.closeDecoder();
    if (this.ws) {
      try {
        this.ws.close(1000, 'client disconnect');
      } catch {
        // Ignore
      }
      this.ws = null;
    }
    if (this.inputWs) {
      try {
        this.inputWs.close(1000, 'client disconnect');
      } catch {
        // Ignore
      }
      this.inputWs = null;
    }
    this.cb.onStatus('disconnected');
  }

  private closeDecoder(): void {
    if (this.decoder) {
      try {
        if (this.decoder.state !== 'closed') {
          this.decoder.close();
        }
      } catch {
        // Ignore
      }
      this.decoder = null;
    }
    this.needKeyFrame = true;
  }

  private clearTimers(): void {
    if (this.reconnectTimer !== null) {
      window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.inputReconnectTimer !== null) {
      window.clearTimeout(this.inputReconnectTimer);
      this.inputReconnectTimer = null;
    }
    if (this.pingTimer !== null) {
      window.clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
    if (this.statsTimer !== null) {
      window.clearInterval(this.statsTimer);
      this.statsTimer = null;
    }
  }

  private async probeWebCodecsH264(): Promise<boolean> {
    if (this.h264FallbackTriggered) return false;
    if (typeof window.VideoDecoder === 'undefined' || typeof window.EncodedVideoChunk === 'undefined') {
      return false;
    }
    try {
      const res = await VideoDecoder.isConfigSupported({
        codec: 'avc1.42C032',
        optimizeForLatency: true,
        hardwareAcceleration: 'prefer-hardware',
      });
      if (res.supported) return true;
      const res2 = await VideoDecoder.isConfigSupported({
        codec: 'avc1.42E02A',
        optimizeForLatency: true,
      });
      return Boolean(res2.supported);
    } catch {
      return false;
    }
  }

  private configureH264Decoder(codec: string, width: number, height: number, avccB64?: string): void {
    this.closeDecoder();
    this.needKeyFrame = true;
    this.lastCodec = codec || this.lastCodec;
    if (avccB64) this.lastAvccB64 = avccB64;

    try {
      const dec = new VideoDecoder({
        output: (vf: VideoFrame) => {
          this.framesInWindow += 1;
          this.activeCodec = 'H.264';
          this.h264ErrorCount = 0;
          this.lastW = vf.displayWidth || width;
          this.lastH = vf.displayHeight || height;
          this.cb.onFrame({
            kind: 'videoframe',
            videoFrame: vf,
            monitor: 0,
            fullWidth: this.lastW,
            fullHeight: this.lastH,
            x: 0,
            y: 0,
            width: this.lastW,
            height: this.lastH,
            isPartial: false,
          });
        },
        error: () => {
          this.h264ErrorCount += 1;
          this.closeDecoder();
          if (this.h264ErrorCount <= 2 && this.lastAvccB64) {
            // Self-heal transient decoder glitches cleanly by requesting a fresh IDR keyframe
            this.sendControl({ type: 'request_keyframe' });
            return;
          }
          this.h264FallbackTriggered = true;
          this.activeCodec = 'JPEG';
          this.sendControl({ type: 'client_caps', webcodecs_h264: false });
        },
      });

      const cfg: VideoDecoderConfig = {
        codec: this.lastCodec,
        codedWidth: width,
        codedHeight: height,
        optimizeForLatency: true,
        hardwareAcceleration: 'prefer-hardware',
      };
      if (this.lastAvccB64) {
        cfg.description = b64ToBytes(this.lastAvccB64);
      }

      dec.configure(cfg);
      this.decoder = dec;
    } catch {
      this.h264FallbackTriggered = true;
      this.activeCodec = 'JPEG';
      this.sendControl({ type: 'client_caps', webcodecs_h264: false });
    }
  }

  private openInputSocket(): void {
    if (this.closedManually) return;
    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const url = `${proto}//${window.location.host}/ws/input?token=${encodeURIComponent(this.token)}`;
    const ws = new WebSocket(url);
    this.inputWs = ws;

    ws.onclose = (ev) => {
      this.inputWs = null;
      if (ev.code === 4401) return;
      if (!this.closedManually) {
        this.inputReconnectTimer = window.setTimeout(() => this.openInputSocket(), 1200);
      }
    };
    ws.onerror = () => {
      // Handled in onclose
    };
  }

  private openControlSocket(): void {
    if (this.closedManually) return;
    this.cb.onStatus('connecting');

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const url = `${proto}//${window.location.host}/ws/control?token=${encodeURIComponent(this.token)}`;
    const ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';
    this.ws = ws;

    ws.onopen = () => {
      this.cb.onStatus('connected');
      this.framesInWindow = 0;
      this.bytesInWindow = 0;

      this.pingTimer = window.setInterval(() => {
        this.sendControl({ type: 'ping', t: Date.now() });
      }, 2000);

      this.statsTimer = window.setInterval(() => {
        this.cb.onStats({
          fps: this.framesInWindow,
          rttMs: this.lastRttMs,
          kbps: Math.round((this.bytesInWindow * 8) / 1000),
          frameWidth: this.lastW,
          frameHeight: this.lastH,
          codec: this.activeCodec,
        });
        this.framesInWindow = 0;
        this.bytesInWindow = 0;
      }, 1000);
    };

    ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') {
        this.handleJson(ev.data);
      } else if (ev.data instanceof ArrayBuffer) {
        this.handleBinary(ev.data);
      }
    };

    ws.onclose = (ev) => {
      if (this.pingTimer !== null) {
        window.clearInterval(this.pingTimer);
        this.pingTimer = null;
      }
      if (this.statsTimer !== null) {
        window.clearInterval(this.statsTimer);
        this.statsTimer = null;
      }
      this.closeDecoder();
      this.ws = null;
      if (ev.code === 4401) {
        this.cb.onStatus('unauthorized');
        return;
      }
      this.cb.onStatus('disconnected');
      if (!this.closedManually) {
        this.reconnectTimer = window.setTimeout(() => this.openControlSocket(), 1500);
      }
    };

    ws.onerror = () => {
      // onclose handles reconnect
    };
  }

  private handleJson(raw: string): void {
    try {
      const msg = JSON.parse(raw);
      if (msg.type === 'hello') {
        this.cb.onHello(msg.device_name, msg.monitors || [], msg.stream, msg.desktop_state);
        if (msg.h264_available) {
          this.probeWebCodecsH264().then((ok) => {
            if (ok) {
              this.sendControl({ type: 'client_caps', webcodecs_h264: true });
            }
          });
        }
      } else if (msg.type === 'h264_config') {
        this.configureH264Decoder(
          String(msg.codec || 'avc1.42C032'),
          Number(msg.width),
          Number(msg.height),
          typeof msg.avcc_b64 === 'string' ? msg.avcc_b64 : undefined
        );
      } else if (msg.type === 'desktop_state') {
        this.cb.onDesktopState(msg as DesktopState);
      } else if (msg.type === 'monitors') {
        this.cb.onMonitors(msg.monitors || []);
      } else if (msg.type === 'pong') {
        if (typeof msg.t === 'number') {
          this.lastRttMs = Math.max(1, Date.now() - msg.t);
        }
      } else if (msg.type === 'clipboard_changed' && typeof msg.text === 'string') {
        this.cb.onClipboardChanged(msg.text);
      }
    } catch {
      // Ignore malformed JSON
    }
  }

  private handleBinary(buf: ArrayBuffer): void {
    if (buf.byteLength < 14) return;
    const view = new DataView(buf);
    const pktType = view.getUint8(0);

    // Type 4: Hardware-decoded H.264 AVCC packet (14B header + 4-byte length-prefixed NALs)
    if (pktType === 4 && buf.byteLength > 14) {
      const flags = view.getUint8(1);
      const isKey = (flags & 1) === 1;
      const ptsUs = Number(view.getBigUint64(6, true));
      this.bytesInWindow += buf.byteLength;

      if (!this.decoder || this.decoder.state !== 'configured') {
        if (isKey && this.lastAvccB64) {
          const w = view.getUint16(2, true);
          const h = view.getUint16(4, true);
          this.configureH264Decoder(this.lastCodec, w, h, this.lastAvccB64);
        } else {
          this.sendControl({ type: 'request_keyframe' });
          return;
        }
      }
      const dec = this.decoder;
      if (!dec || dec.state !== 'configured') {
        return;
      }

      if (this.needKeyFrame && !isKey) {
        return;
      }

      if (!isKey && dec.decodeQueueSize > 5) {
        this.needKeyFrame = true;
        this.sendControl({ type: 'request_keyframe' });
        return;
      }

      try {
        const chunk = new EncodedVideoChunk({
          type: isKey ? 'key' : 'delta',
          timestamp: ptsUs,
          data: new Uint8Array(buf, 14),
        });
        dec.decode(chunk);
        this.needKeyFrame = false;
      } catch {
        this.needKeyFrame = true;
        this.sendControl({ type: 'request_keyframe' });
      }
      return;
    }

    // Type 1 (Full JPEG) & Type 3 (Partial dirty-rect JPEG)
    let monitor = 0;
    let fullWidth = 0;
    let fullHeight = 0;
    let x = 0;
    let y = 0;
    let width = 0;
    let height = 0;
    let isPartial = false;
    let jpegOffset = 0;

    if (pktType === 1 && buf.byteLength > 14) {
      monitor = view.getUint8(1);
      fullWidth = view.getUint16(2, true);
      fullHeight = view.getUint16(4, true);
      width = fullWidth;
      height = fullHeight;
      isPartial = false;
      jpegOffset = 14;
    } else if (pktType === 3 && buf.byteLength > 22) {
      monitor = view.getUint8(1);
      fullWidth = view.getUint16(2, true);
      fullHeight = view.getUint16(4, true);
      x = view.getUint16(6, true);
      y = view.getUint16(8, true);
      width = view.getUint16(10, true);
      height = view.getUint16(12, true);
      isPartial = true;
      jpegOffset = 22;
    } else {
      return;
    }

    this.bytesInWindow += buf.byteLength;
    this.activeCodec = 'JPEG';
    this.lastW = fullWidth;
    this.lastH = fullHeight;

    const blob = new Blob([new Uint8Array(buf, jpegOffset)], { type: 'image/jpeg' });
    this.decodeChain = this.decodeChain
      .then(() => createImageBitmap(blob))
      .then((bitmap) => {
        this.framesInWindow += 1;
        this.cb.onFrame({
          kind: 'bitmap',
          bitmap,
          monitor,
          fullWidth,
          fullHeight,
          x,
          y,
          width,
          height,
          isPartial,
        });
        this.sendControl({ type: 'ack' });
      })
      .catch(() => {
        this.sendControl({ type: 'ack' });
      });
  }

  public sendControl(payload: Record<string, unknown>): void {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(payload));
    }
  }

  /** Route all interactive touch/mouse/scroll/keyboard events over dedicated /ws/input for <2ms latency */
  public sendInput(payload: Record<string, unknown>): void {
    if (this.inputWs && this.inputWs.readyState === WebSocket.OPEN) {
      this.inputWs.send(JSON.stringify(payload));
    } else {
      this.sendControl(payload);
    }
  }

  public updateStream(cfg: Partial<StreamSettings> & { paused?: boolean; refresh_monitors?: boolean }): void {
    this.sendControl({ type: 'stream_config', ...cfg });
  }

  public moveAbs(nx: number, ny: number, monitor?: number): void {
    this.sendInput({ type: 'mouse_move_abs', nx, ny, ...(monitor !== undefined ? { monitor } : {}) });
  }

  public mouseButton(
    button: 'left' | 'right' | 'middle',
    action: 'down' | 'up' | 'click' | 'dblclick',
    pos?: { nx: number; ny: number; monitor?: number }
  ): void {
    this.sendInput({
      type: 'mouse_button',
      button,
      action,
      ...(pos ? pos : {}),
    });
  }

  public mouseWheel(dx: number, dy: number): void {
    this.sendInput({ type: 'mouse_wheel', dx, dy });
  }

  public sendKey(code: string, action: 'down' | 'up' | 'tap' = 'tap'): void {
    this.sendInput({ type: 'key', code, action });
  }

  public sendHotkey(keys: string[]): void {
    this.sendInput({ type: 'hotkey', keys });
  }

  public sendText(text: string, useClipboard = false): void {
    if (!text) return;
    this.sendInput({ type: 'text', text, use_clipboard: useClipboard });
  }

  public releaseKeys(): void {
    this.sendInput({ type: 'release_keys' });
  }
}
