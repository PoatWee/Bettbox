import { AbilityConstant, UIAbility, Want, common, bundleManager } from '@kit.AbilityKit';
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
const TAG = 'KeepAliveAbility';

/** AppPlugin 在 stopBackgroundTask 时发布，通知替身自毁 */
export const EVENT_KEEPALIVE_STOP = 'com.appshub.bettboxxx.KEEPALIVE_STOP';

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

  static isRunning(): boolean {
    return KeepAliveAbility.running;
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.warn(DOMAIN, TAG, 'onCreate: keep-alive surrogate started');
    KeepAliveAbility.running = true;
    KeepAliveStore.init(this.context.filesDir);
    KeepAliveStore.write({ surrogateHeartbeatAt: Date.now() });
    this.heartbeatId = setInterval(() => {
      KeepAliveStore.write({ surrogateHeartbeatAt: Date.now() });
      this.probeAndRebuild();
    }, 5000);
    this.subscribeStopEvents();
    this.bindVpnExtension();
    this.registerCancelListener();
    this.applyLongTask().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'apply long task failed: %{public}s', JSON.stringify(err));
    });
  }

  onDestroy(): void {
    hilog.warn(DOMAIN, TAG, 'onDestroy: keep-alive surrogate stopped');
    KeepAliveAbility.running = false;
    if (this.heartbeatId >= 0) { clearInterval(this.heartbeatId); this.heartbeatId = -1; }
    KeepAliveStore.write({ surrogateHeartbeatAt: 0 });
    if (this.subscriber) {
      commonEventManager.unsubscribe(this.subscriber, () => {});
      this.subscriber = null;
    }
  }

  /** 无界面：不加载任何页面，仅作长时任务凭证持有者 */
  onWindowStageCreate(): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageCreate: no UI');
  }

  private subscribeStopEvents(): void {
    const info: commonEventManager.CommonEventSubscribeInfo = {
      events: [EVENT_VPN_STOPPED, EVENT_KEEPALIVE_STOP]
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
            hilog.warn(DOMAIN, TAG, 'stop event received: %{public}s', data.event);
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
  private probeAndRebuild(): void {
    if (this.probing || this.destroying || this.userStopped) {
      return;
    }
    const snap = KeepAliveStore.read();
    if (snap.runState !== 'RUNNING' || snap.vpnConfig.length === 0 || this.rebuildBudget <= 0) {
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
      if (!vpnAlive && !this.userStopped && !this.destroying && this.rebuildBudget > 0) {
        this.rebuildBudget--;
        hilog.warn(DOMAIN, TAG, 'probe: tunnel gone, rebuilding (budget %{public}d)', this.rebuildBudget);
        await this.rebuildTunnel(snap.vpnConfig, snap.corePayload);
      }
    }).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'probe failed: %{public}s', JSON.stringify(e));
    }).finally(() => { this.probing = false; });
  }

  /**
   * v6 绑定锚点（对照 tljk/FlClash-ohos TempAbility 机制自写，GPL-3.0）：
   * 替身 connectServiceExtensionAbility 绑定 VPN 扩展并持有连接，
   * 主界面划掉后绑定仍在，系统不回收扩展；断开回调触发探活重建。
   * v5 替身只持长时任务、从不绑定扩展，是划掉即停的另一根因。
   * ArkClash 不弹卡靠内核在扩展进程+Entry 长时任务，我们内核已迁扩展，
   * 再加绑定锚点双保险，卡片只作拉起替身的兜底。
   */
  private vpnBindId: number = -1;
  private bindVpnExtension(): void {
    try {
      const want: Want = { bundleName: 'com.appshub.bettboxxx', abilityName: 'BettboxVpnAbility' };
      this.vpnBindId = this.context.connectServiceExtensionAbility(want, {
        onConnect: (elementName: bundleManager.ElementName, remote: rpc.RemoteObject) => {
          hilog.warn(DOMAIN, TAG, 'vpn extension bound, anchor held');
        },
        onDisconnect: (elementName: bundleManager.ElementName) => {
          hilog.warn(DOMAIN, TAG, 'vpn extension bind disconnected');
          this.vpnBindId = -1;
          if (!this.destroying && !this.userStopped) {
            setTimeout(() => { this.probeAndRebuild(); this.bindVpnExtension(); }, 2000);
          }
        },
        onFailed: (code: number) => {
          hilog.warn(DOMAIN, TAG, 'vpn extension bind failed code=%{public}d', code);
          this.vpnBindId = -1;
        }
      } as common.ConnectOptions);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'bindVpnExtension error: %{public}s', JSON.stringify(e));
    }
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
      this.context, ['taskKeeping', 'dataTransfer'], agent);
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
