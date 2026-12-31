import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent } from '@kit.AbilityKit';
import commonEventManager from '@ohos.commonEventManager';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EVENT_VPN_STOPPED } from '../vpnability/BettboxVpnAbility';
import { KeepAliveStore } from './KeepAliveStore';
import vpnExtension from '@ohos.net.vpnExtension';
import connection from '@ohos.net.connection';

const DOMAIN = 0x0001;

class KeepAliveReply implements rpc.Parcelable {
  marshalling(parcel: rpc.MessageSequence): boolean { parcel.writeInt(0); return true; }
  unmarshalling(parcel: rpc.MessageSequence): boolean { parcel.readInt(); return true; }
}
const TAG = 'KeepAliveAbility';

/** AppPlugin 在 stopBackgroundTask 时发布，通知替身自毁 */
export const EVENT_KEEPALIVE_STOP = 'com.appshub.bettboxxx.KEEPALIVE_STOP';
/** v10: Entry 请求替身启动 VPN（持有者转移）。配置经快照传递。 */
export const EVENT_VPN_START_REQUEST = 'com.appshub.bettboxxx.VPN_START_REQUEST';

/**
 * 卡片保活替身 Ability（借鉴 FlClash 鸿蒙版 TempAbility 思路重写）。
 *
 * 作用：用户开启「从最近任务中隐藏」后，主界面 EntryAbility 可被划掉，
 * 需要另一个 Ability 独立持有长时任务凭证，避免 VPN 随主界面一起被系统回收。
 * 本 Ability 不导出、不显示界面，由服务卡片预览渲染时经 postCardAction
 * 的 call 动作拉起（见 ets/widget/WidgetCard.ets）。
 *
 * 生命周期：
 * - onCreate：申请 taskKeeping 长时任务、订阅 VPN 停止与主动停止事件；
 * - 长时任务被系统取消：1 秒后自动重申请（预算内）；
 * - 收到 EVENT_VPN_STOPPED / EVENT_KEEPALIVE_STOP：停长时任务并自毁。
 */
export default class KeepAliveAbility extends UIAbility {
  private static running: boolean = false;
  private subscriber: commonEventManager.CommonEventSubscriber | null = null;
  private reapplyBudget: number = 3;
  private destroying: boolean = false;
  private heartbeatId: number = -1;
  private userStopped: boolean = false;
  private rebuildBudget: number = 3;
  private vpnBindId: number = -1;
  private vpnBoundSession: string = '';

  static isRunning(): boolean {
    return KeepAliveAbility.running;
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.warn(DOMAIN, TAG, 'onCreate: keep-alive surrogate started');
    // v10: 注册卡片 call 方法（对齐 ArkClash WidgetActionAbility）
    try {
      this.callee.on('keepAlive', (data: rpc.MessageSequence): KeepAliveReply => {
        hilog.warn(DOMAIN, TAG, 'v10 callee keepAlive called');
        return new KeepAliveReply();
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'v10 callee.on failed: %{public}s', JSON.stringify(e));
    }
    KeepAliveAbility.running = true;
    KeepAliveStore.init(this.context.filesDir);
    KeepAliveStore.write({ surrogateHeartbeatAt: Date.now(), anchorUp: true });
    hilog.warn(DOMAIN, TAG, 'v10 anchor UP (holder=surrogate, staying resident)');
    this.heartbeatId = setInterval(() => {
      KeepAliveStore.write({ surrogateHeartbeatAt: Date.now() });
      // v10 兜底：启动请求事件若在订阅就绪前发出，心跳轮询接管 STARTING
      const pendingSnap = KeepAliveStore.read();
      if (pendingSnap.runState === 'STARTING' && pendingSnap.holder === 'surrogate' &&
        pendingSnap.sessionId !== this.vpnBoundSession) {
        this.startVpnFromSnapshot();
      }
      this.tryBindVpnExtension();
      this.probeAndRebuild();
    }, 5000);
    this.subscribeStopEvents();
    const pending = KeepAliveStore.read();
    if (pending.runState === 'STARTING' && pending.vpnConfig.length > 0) {
      hilog.warn(DOMAIN, TAG, 'v10 pending STARTING snapshot, surrogate takes over start');
      setTimeout(() => { this.startVpnFromSnapshot(); }, 300);
    }
    // v7: 不再 connectServiceExtensionAbility 绑定 VPN 扩展。BettboxVpnAbility
    // 全部建链在 onCreate(want)，替身在正式 startVpn 前绑定会把扩展实例以空
    // want 提前创建（无 vpnConfig 直接报失败），随后 startVpnExtensionAbility
    // 投递到已存在实例、onCreate 不再执行，TUN 永不创建 -> VPN 启动失败。
    // FlClash 能绑定是因其扩展实现 onConnect；我们改靠长时任务+探活重建锚定。
    hilog.warn(DOMAIN, TAG, 'v7: surrogate up, no vpn bind (bind poisoned onCreate)');
    this.registerCancelListener();
    this.applyLongTask().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'apply long task failed: %{public}s', JSON.stringify(err));
    });
  }

  onDestroy(): void {
    this.unbindVpnExtension();
    hilog.warn(DOMAIN, TAG, 'onDestroy: keep-alive surrogate stopped');
    KeepAliveAbility.running = false;
    if (this.heartbeatId >= 0) { clearInterval(this.heartbeatId); this.heartbeatId = -1; }
    KeepAliveStore.write({ surrogateHeartbeatAt: 0, anchorUp: false });
    if (this.subscriber) {
      commonEventManager.unsubscribe(this.subscriber, () => {});
      this.subscriber = null;
    }
  }

  // v10: 不实现 onWindowStageCreate（对齐 TempAbility，无窗口后台锚点）


  /**
   * v9 绑定 VPN 扩展（ArkClash 机制）：TUN 建立后 connectServiceExtensionAbility
   * 绑定扩展，系统按绑定方优先级+100 计算扩展进程优先级（无绑定固定 500 先被回收）。
   * v6 失败是绑定太早+扩展无 onConnect 把空 want 实例提前创建；现扩展已实现
   * onConnect，且只在快照 RUNNING（TUN 已建）后绑定，不再毒化 onCreate。
   */
  private tryBindVpnExtension(): void {
    if (this.destroying || this.userStopped || this.vpnBindId >= 0) return;
    const snap = KeepAliveStore.read();
    if (snap.runState !== 'RUNNING' || snap.sessionId.length === 0) return;
    if (this.vpnBoundSession === snap.sessionId) return;
    try {
      const id = this.context.connectServiceExtensionAbility({
        bundleName: 'com.appshub.bettboxxx',
        abilityName: 'BettboxVpnAbility',
        parameters: { 'hostBinding': true, 'sessionId': snap.sessionId }
      }, {
        onConnect: (element, remote) => {
          hilog.warn(DOMAIN, TAG, 'v9 vpn extension bound session=%{public}s', snap.sessionId);
        },
        onDisconnect: (element) => {
          hilog.warn(DOMAIN, TAG, 'v9 vpn extension bind disconnected');
          this.vpnBindId = -1;
          this.vpnBoundSession = '';
        },
        onFailed: (code) => {
          hilog.warn(DOMAIN, TAG, 'v9 vpn bind failed code=%{public}d', code);
          this.vpnBindId = -1;
          this.vpnBoundSession = '';
        }
      });
      this.vpnBindId = id;
      this.vpnBoundSession = snap.sessionId;
      hilog.warn(DOMAIN, TAG, 'v9 bind requested id=%{public}d session=%{public}s', id, snap.sessionId);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'v9 bind threw: %{public}s', JSON.stringify(e));
    }
  }

  private unbindVpnExtension(): void {
    if (this.vpnBindId < 0) return;
    try { this.context.disconnectServiceExtensionAbility(this.vpnBindId); } catch (e) {}
    this.vpnBindId = -1;
    this.vpnBoundSession = '';
  }

  /**
   * v10 持有者转移（对齐 FlClash TempAbility.connect / 1.20.3 锚点）：
   * VPN 扩展由替身启动并绑定持有，不再由 Entry 启动。用户实测划掉替身卡
   * VPN 还在、划掉主界面卡就结束，证明 Entry 是持有者；转移后划掉主界面
   * 只终止 Entry，替身 mission+长时任务托住主进程与隧道。
   */
  private startingVpn: boolean = false;
  private startVpnFromSnapshot(): void {
    if (this.startingVpn || this.destroying) return;
    const snap = KeepAliveStore.read();
    if (snap.vpnConfig.length === 0 || snap.sessionId.length === 0) {
      hilog.warn(DOMAIN, TAG, 'v10 start request but snapshot empty');
      return;
    }
    this.startingVpn = true;
    this.userStopped = false;
    this.rebuildBudget = 3;
    KeepAliveStore.write({ holder: 'surrogate', anchorUp: true });
    hilog.warn(DOMAIN, TAG, 'v10 surrogate starting VPN session=%{public}s', snap.sessionId);
    vpnExtension.startVpnExtensionAbility({
      bundleName: 'com.appshub.bettboxxx',
      abilityName: 'BettboxVpnAbility',
      parameters: {
        'vpnConfig': snap.vpnConfig,
        'sockPath': snap.sockPath,
        'corePayload': snap.corePayload,
        'sessionId': snap.sessionId
      }
    }).then(() => {
      hilog.warn(DOMAIN, TAG, 'v10 surrogate startVpnExtensionAbility ok, binding');
      this.bindVpnExtensionNow(snap.sessionId);
    }).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'v10 surrogate start VPN failed: %{public}s', JSON.stringify(e));
    }).finally(() => { this.startingVpn = false; });
  }

  private bindVpnExtensionNow(sessionId: string): void {
    if (this.vpnBindId >= 0) return;
    try {
      const id = this.context.connectServiceExtensionAbility({
        bundleName: 'com.appshub.bettboxxx',
        abilityName: 'BettboxVpnAbility',
        parameters: { 'hostBinding': true, 'sessionId': sessionId }
      }, {
        onConnect: (element, remote) => {
          hilog.warn(DOMAIN, TAG, 'v10 vpn extension bound to surrogate session=%{public}s', sessionId);
        },
        onDisconnect: (element) => {
          hilog.warn(DOMAIN, TAG, 'v10 vpn bind disconnected');
          this.vpnBindId = -1;
          this.vpnBoundSession = '';
        },
        onFailed: (code) => {
          hilog.warn(DOMAIN, TAG, 'v10 vpn bind failed code=%{public}d', code);
          this.vpnBindId = -1;
          this.vpnBoundSession = '';
        }
      });
      this.vpnBindId = id;
      this.vpnBoundSession = sessionId;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'v10 bind threw: %{public}s', JSON.stringify(e));
    }
  }

  private subscribeStopEvents(): void {
    const info: commonEventManager.CommonEventSubscribeInfo = {
      events: [EVENT_VPN_STOPPED, EVENT_KEEPALIVE_STOP, EVENT_VPN_START_REQUEST]
    };
    commonEventManager.createSubscriber(info,
      (err: BusinessError, subscriber: commonEventManager.CommonEventSubscriber) => {
        if (err || !subscriber) {
          hilog.warn(DOMAIN, TAG, 'createSubscriber failed: %{public}s', JSON.stringify(err));
          return;
        }
        this.subscriber = subscriber;
        commonEventManager.subscribe(subscriber,
          (subErr: BusinessError, data: commonEventManager.CommonEventData) => {
            if (subErr) {
              return;
            }
            hilog.warn(DOMAIN, TAG, 'event received: %{public}s', data.event);
            if (data.event === EVENT_VPN_START_REQUEST) {
              this.startVpnFromSnapshot();
              return;
            }
            if (data.event === EVENT_KEEPALIVE_STOP) {
              this.userStopped = true;
              this.selfDestroy();
              return;
            }
            // 二期接管重建：快照仍 RUNNING 且非用户主动停，说明扩展被系统回收，
            // 按快照 vpnConfig+corePayload 重拉扩展重建隧道（预算 3 次防热循环）
            const snap = KeepAliveStore.read();
            if (!this.userStopped && snap.runState === 'RUNNING' && snap.vpnConfig.length > 0 &&
              this.rebuildBudget > 0) {
              this.rebuildBudget--;
              hilog.warn(DOMAIN, TAG, 'tunnel lost, rebuilding from snapshot (budget %{public}d)',
                this.rebuildBudget);
              setTimeout(() => { this.rebuildTunnel(snap.vpnConfig, snap.corePayload); }, 2000);
              return;
            }
            this.selfDestroy();
          });
      });
  }

  /**
   * v6 周期探活：v5 重建只靠 EVENT_VPN_STOPPED，扩展被系统强杀时该事件
   * 可能不到达（onDestroy 来不及广播），重建永不触发。改为替身每 5 秒
   * 查快照+系统 VPN 接口，RUNNING 但接口消失且非用户停则按预算重建。
   */
  private probing: boolean = false;
  private probeMissCount: number = 0;
  private probeAndRebuild(): void {
    if (this.probing || this.destroying || this.userStopped) {
      return;
    }
    const snap = KeepAliveStore.read();
    if (snap.runState !== 'RUNNING' || snap.vpnConfig.length === 0 || this.rebuildBudget <= 0) {
      this.probeMissCount = 0;
      return;
    }
    // v7 启动宽限：RUNNING 写入后 25 秒内隧道可能还在建链/核心启动，
    // 此间探活误判会并发重建抢占正式启动。且要求连续 2 次探不到才重建。
    if (snap.runStateAt > 0 && Date.now() - snap.runStateAt < 25000) {
      hilog.warn(DOMAIN, TAG, 'probe: within start grace, skip');
      return;
    }
    this.probing = true;
    connection.getAllNets().then(async (nets: connection.NetHandle[]) => {
      let vpnAlive = false;
      for (const net of nets) {
        try {
          const caps = await connection.getNetCapabilities(net);
          if (caps.bearerTypes.includes(connection.NetBearType.BEARER_VPN)) {
            vpnAlive = true;
            break;
          }
        } catch (e) {}
      }
      hilog.warn(DOMAIN, TAG, 'probe: runState=RUNNING vpnAlive=%{public}s budget=%{public}d',
        `${vpnAlive}`, this.rebuildBudget);
      if (vpnAlive) { this.probeMissCount = 0; }
      if (!vpnAlive && !this.userStopped && !this.destroying && this.rebuildBudget > 0) {
        this.probeMissCount++;
        if (this.probeMissCount < 2) {
          hilog.warn(DOMAIN, TAG, 'probe: miss 1/2, wait next cycle');
          return;
        }
        this.probeMissCount = 0;
        this.rebuildBudget--;
        hilog.warn(DOMAIN, TAG, 'probe: tunnel gone, rebuilding (budget %{public}d)', this.rebuildBudget);
        await this.rebuildTunnel(snap.vpnConfig, snap.corePayload);
      }
    }).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'probe failed: %{public}s', JSON.stringify(e));
    }).finally(() => { this.probing = false; });
  }

  private async rebuildTunnel(vpnConfig: string, corePayload: string): Promise<void> {
    try {
      await vpnExtension.startVpnExtensionAbility({
        bundleName: 'com.appshub.bettboxxx',
        abilityName: 'BettboxVpnAbility',
        parameters: {
          'vpnConfig': vpnConfig,
          'corePayload': corePayload,
          'sessionId': `rebuild_${Date.now()}`
        }
      });
      hilog.warn(DOMAIN, TAG, 'tunnel rebuild requested');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'tunnel rebuild failed: %{public}s', JSON.stringify(e));
    }
  }

  private registerCancelListener(): void {
    try {
      backgroundTaskManager.on('continuousTaskCancel', () => {
        if (this.destroying || this.reapplyBudget <= 0) {
          return;
        }
        this.reapplyBudget--;
        hilog.warn(DOMAIN, TAG, 'continuous task cancelled, reapply in 1s (budget %{public}d)',
          this.reapplyBudget);
        setTimeout(() => {
          if (!this.destroying) {
            this.applyLongTask().catch((err: Error) => {
              hilog.warn(DOMAIN, TAG, 'reapply failed: %{public}s', JSON.stringify(err));
            });
          }
        }, 1000);
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register cancel listener failed: %{public}s', JSON.stringify(err));
    }
  }

  private async applyLongTask(): Promise<void> {
    const wantInfo: wantAgent.WantAgentInfo = {
      wants: [{ bundleName: 'com.appshub.bettboxxx', abilityName: 'EntryAbility' }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 1,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    const agent = await wantAgent.getWantAgent(wantInfo);
    const notification = await backgroundTaskManager.startBackgroundRunning(
      this.context, ['taskKeeping'], agent); // v10 单模式：复合 dataTransfer 无进度会被取消连带替身
    this.reapplyBudget = 3;
    hilog.warn(DOMAIN, TAG, 'taskKeeping long task applied, notificationId=%{public}d',
      notification?.notificationId ?? -1);
  }

  private selfDestroy(): void {
    if (this.destroying) {
      return;
    }
    this.destroying = true;
    backgroundTaskManager.stopBackgroundRunning(this.context)
      .catch((err: Error) => {
        hilog.info(DOMAIN, TAG, 'stop long task skipped: %{public}s', JSON.stringify(err));
      })
      .finally(() => {
        this.context.terminateSelf().catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(err));
        });
      });
  }
}
