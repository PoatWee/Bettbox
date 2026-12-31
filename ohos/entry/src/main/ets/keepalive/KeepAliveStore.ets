import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';

const DOMAIN = 0x0001;
const TAG = 'KeepAliveStore';
const STORE_FILE = 'bettboxxx_keepalive_state.json';
const HEARTBEAT_FILE = 'bettboxxx_keepalive_heartbeat.json';

/**
 * 保活状态快照（二期一期机制，借鉴 1.20.3 KeepAliveStore 设计自写）。
 *
 * 此前全部状态是进程内静态变量：主进程被划掉杀掉后，替身不知道
 * 「之前 VPN 是开的、配置是什么、hidden 开没开」，无人能接管重建。
 * 快照落盘到应用 filesDir，主进程/替身同应用可读；VPN 扩展处于
 * 隔离 SELinux 域，未必能读此文件，扩展所需 payload 仍经 want 下发，
 * 快照主要供替身探活接管与冷启动恢复 hidden。
 */
interface HeartbeatState {
  surrogateHeartbeatAt: number;
  anchorUp: boolean;
}

export interface KeepAliveSnapshot {
  runState: string; // 'RUNNING' | 'STOPPED'
  excludeFromRecents: boolean;
  externalController: string;
  vpnConfig: string;
  corePayload: string;
  sessionId: string;
  surrogateHeartbeatAt: number;
  updatedAt: number;
  runStateAt: number; // runState 最近一次变更时间，探活宽限用（心跳不刷新它）
  anchorUp: boolean; // v10 替身锚点已就位（对齐 FlClash excludeState 门控）
  holder: string; // v10 VPN 持有者：'surrogate' | 'entry' | ''
  sockPath: string;
  startedAt: number; // v13 VPN 启动时刻，重开恢复运行时间计时
}

function emptySnapshot(): KeepAliveSnapshot {
  return {
    runState: 'STOPPED',
    excludeFromRecents: false,
    externalController: '',
    vpnConfig: '',
    corePayload: '',
    sessionId: '',
    surrogateHeartbeatAt: 0,
    updatedAt: 0,
    runStateAt: 0,
    anchorUp: false,
    holder: '',
    sockPath: '',
    startedAt: 0
  };
}

export class KeepAliveStore {
  private static dir: string = '';

  static init(filesDir: string): void {
    if (filesDir && filesDir.length > 0) {
      KeepAliveStore.dir = filesDir;
    }
  }

  private static path(): string {
    return `${KeepAliveStore.dir}/${STORE_FILE}`;
  }

  static read(): KeepAliveSnapshot {
    if (!KeepAliveStore.dir) {
      return emptySnapshot();
    }
    try {
      const file = fs.openSync(KeepAliveStore.path(), fs.OpenMode.READ_ONLY);
      try {
        const stat = fs.statSync(KeepAliveStore.path());
        const buf = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
        // v11: corePayload 可达数百 KB，spread 解码会栈溢出被 catch 吞成空快照
        const text = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(buf));
        const parsed = JSON.parse(text) as KeepAliveSnapshot;
        const snap = emptySnapshot();
        snap.runState = parsed.runState ?? snap.runState;
        snap.excludeFromRecents = parsed.excludeFromRecents ?? false;
        snap.externalController = parsed.externalController ?? '';
        snap.vpnConfig = parsed.vpnConfig ?? '';
        snap.corePayload = parsed.corePayload ?? '';
        snap.sessionId = parsed.sessionId ?? '';
        snap.surrogateHeartbeatAt = parsed.surrogateHeartbeatAt ?? 0;
        snap.updatedAt = parsed.updatedAt ?? 0;
        snap.runStateAt = parsed.runStateAt ?? 0;
        snap.anchorUp = parsed.anchorUp ?? false;
        snap.holder = parsed.holder ?? '';
        snap.sockPath = parsed.sockPath ?? '';
        snap.startedAt = parsed.startedAt ?? 0;
        const hb = KeepAliveStore.readHeartbeat();
        if (hb.surrogateHeartbeatAt > 0) snap.surrogateHeartbeatAt = hb.surrogateHeartbeatAt;
        snap.anchorUp = hb.anchorUp;
        return snap;
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      return emptySnapshot();
    }
  }

  private static readHeartbeat(): HeartbeatState {
    try {
      const path = `${KeepAliveStore.dir}/${HEARTBEAT_FILE}`;
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const stat = fs.statSync(path);
        const buf = new ArrayBuffer(stat.size);
        fs.readSync(file.fd, buf, { offset: 0, length: stat.size });
        const parsed = JSON.parse(new util.TextDecoder('utf-8')
          .decodeToString(new Uint8Array(buf))) as HeartbeatState;
        return {
          surrogateHeartbeatAt: parsed.surrogateHeartbeatAt ?? 0,
          anchorUp: parsed.anchorUp ?? false
        };
      } finally { fs.closeSync(file); }
    } catch (e) {
      return { surrogateHeartbeatAt: 0, anchorUp: false };
    }
  }

  static write(patch: Partial<KeepAliveSnapshot>): void {
    if (!KeepAliveStore.dir) {
      return;
    }
    // v11: 心跳/锚点单独小文件，避免每 5 秒读-改-写整份大快照与
    // Entry 写 STARTING 竞态互相覆盖（配置被心跳旧值冲掉）。
    const keys = Object.keys(patch);
    const heartbeatOnly = keys.every((k: string) =>
      k === 'surrogateHeartbeatAt' || k === 'anchorUp');
    if (heartbeatOnly) {
      try {
        const cur = KeepAliveStore.readHeartbeat();
        if (patch.surrogateHeartbeatAt !== undefined) cur.surrogateHeartbeatAt = patch.surrogateHeartbeatAt;
        if (patch.anchorUp !== undefined) cur.anchorUp = patch.anchorUp;
        const bytes = new util.TextEncoder().encodeInto(JSON.stringify(cur));
        const file = fs.openSync(`${KeepAliveStore.dir}/${HEARTBEAT_FILE}`,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try { fs.writeSync(file.fd, bytes.buffer); } finally { fs.closeSync(file); }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'write heartbeat failed: %{public}s', JSON.stringify(e));
      }
      return;
    }
    try {
      const snap = KeepAliveStore.read();
      if (patch.runState !== undefined && patch.runState !== snap.runState) { snap.runState = patch.runState; snap.runStateAt = Date.now(); }
      if (patch.excludeFromRecents !== undefined) snap.excludeFromRecents = patch.excludeFromRecents;
      if (patch.externalController !== undefined) snap.externalController = patch.externalController;
      if (patch.vpnConfig !== undefined) snap.vpnConfig = patch.vpnConfig;
      if (patch.corePayload !== undefined) snap.corePayload = patch.corePayload;
      if (patch.sessionId !== undefined) snap.sessionId = patch.sessionId;
      if (patch.surrogateHeartbeatAt !== undefined) snap.surrogateHeartbeatAt = patch.surrogateHeartbeatAt;
      if (patch.anchorUp !== undefined) {
        snap.anchorUp = patch.anchorUp;
        KeepAliveStore.write({ anchorUp: patch.anchorUp });
      }
      if (patch.holder !== undefined) snap.holder = patch.holder;
      if (patch.sockPath !== undefined) snap.sockPath = patch.sockPath;
      if (patch.startedAt !== undefined) snap.startedAt = patch.startedAt;
      snap.updatedAt = Date.now();
      const text = JSON.stringify(snap);
      const bytes = new util.TextEncoder().encodeInto(text);
      const file = fs.openSync(KeepAliveStore.path(),
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, bytes.buffer);
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write snapshot failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 替身真实存活：心跳 15 秒内新鲜才算活，替代跨进程不可靠的静态标记 */
  static surrogateAlive(): boolean {
    const snap = KeepAliveStore.read();
    return snap.surrogateHeartbeatAt > 0 && Date.now() - snap.surrogateHeartbeatAt < 15000;
  }
}
