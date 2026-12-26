/**
 * Low-latency WebAudio PCM16 streaming player for Windows WASAPI Loopback audio.
 * Designed for iOS / iPadOS Safari (unlocked via user gesture).
 */
export class RemoteAudioPlayer {
  private ws: WebSocket | null = null;
  private ctx: AudioContext | null = null;
  private gainNode: GainNode | null = null;
  private sampleRate = 48000;
  private channels = 2;
  private nextPlayTime = 0;
  private volume = 1.0;
  private running = false;

  public onStateChange?: (state: 'off' | 'connecting' | 'playing' | 'error', detail?: string) => void;

  public async start(token: string): Promise<void> {
    this.stop();
    this.running = true;
    this.onStateChange?.('connecting');

    try {
      const AudioCtx = window.AudioContext || (window as unknown as { webkitAudioContext: typeof AudioContext }).webkitAudioContext;
      this.ctx = new AudioCtx();
      if (this.ctx.state === 'suspended') {
        await this.ctx.resume();
      }
      this.gainNode = this.ctx.createGain();
      this.gainNode.gain.value = this.volume;
      this.gainNode.connect(this.ctx.destination);
      this.nextPlayTime = this.ctx.currentTime + 0.05;
    } catch (err) {
      this.stop();
      this.onStateChange?.('error', `无法初始化音频播放: ${String(err)}`);
      return;
    }

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const url = `${proto}//${window.location.host}/ws/audio?token=${encodeURIComponent(token)}`;
    const ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';
    this.ws = ws;

    ws.onmessage = (ev) => {
      if (!this.running || !this.ctx || !this.gainNode) return;
      if (typeof ev.data === 'string') {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === 'audio_format') {
            this.sampleRate = Number(msg.sample_rate) || 48000;
            this.channels = Math.max(1, Math.min(2, Number(msg.channels) || 2));
            this.nextPlayTime = this.ctx.currentTime + 0.05;
            this.onStateChange?.('playing', msg.device_name || 'Windows 音频');
          } else if (msg.type === 'audio_error') {
            this.stop();
            this.onStateChange?.('error', msg.message || '音频回传不可用');
          }
        } catch {
          // Ignore
        }
        return;
      }

      if (ev.data instanceof ArrayBuffer) {
        this.enqueuePcm16(ev.data);
      }
    };

    ws.onerror = () => {
      if (this.running) {
        this.onStateChange?.('error', '音频连接中断');
      }
    };

    ws.onclose = () => {
      if (this.running) {
        this.running = false;
        this.onStateChange?.('off');
      }
    };
  }

  private enqueuePcm16(buffer: ArrayBuffer): void {
    const ctx = this.ctx;
    const gain = this.gainNode;
    if (!ctx || !gain) return;

    const pcm16 = new Int16Array(buffer);
    const ch = this.channels;
    const frameCount = Math.floor(pcm16.length / ch);
    if (frameCount <= 0) return;

    const audioBuf = ctx.createBuffer(ch, frameCount, this.sampleRate);
    if (ch === 1) {
      const out = audioBuf.getChannelData(0);
      for (let i = 0; i < frameCount; i++) {
        out[i] = pcm16[i] / 32768;
      }
    } else {
      const left = audioBuf.getChannelData(0);
      const right = audioBuf.getChannelData(1);
      for (let i = 0; i < frameCount; i++) {
        left[i] = pcm16[i * 2] / 32768;
        right[i] = pcm16[i * 2 + 1] / 32768;
      }
    }

    const now = ctx.currentTime;
    // Clamp jitter window so audio stays tightly synced (<180ms max buffer)
    if (this.nextPlayTime < now + 0.005 || this.nextPlayTime > now + 0.22) {
      this.nextPlayTime = now + 0.04;
    }

    const src = ctx.createBufferSource();
    src.buffer = audioBuf;
    src.connect(gain);
    src.start(this.nextPlayTime);
    this.nextPlayTime += audioBuf.duration;
  }

  public setVolume(v: number): void {
    this.volume = Math.max(0, Math.min(1, v));
    if (this.gainNode) {
      this.gainNode.gain.value = this.volume;
    }
  }

  public stop(): void {
    this.running = false;
    if (this.ws) {
      try {
        this.ws.close();
      } catch {
        // Ignore
      }
      this.ws = null;
    }
    if (this.ctx) {
      try {
        this.ctx.close();
      } catch {
        // Ignore
      }
      this.ctx = null;
      this.gainNode = null;
    }
    this.onStateChange?.('off');
  }
}
