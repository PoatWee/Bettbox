import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent } from '@kit.AbilityKit';
import commonEventManager from '@ohos.commonEventManager';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { EVENT_VPN_STOPPED } from '../vpnability/BettboxVpnAbility';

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

  static isRunning(): boolean {
    return KeepAliveAbility.running;
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.warn(DOMAIN, TAG, 'onCreate: keep-alive surrogate started');
    KeepAliveAbility.running = true;
    this.subscribeStopEvents();
    this.registerCancelListener();
    this.applyLongTask().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'apply long task failed: %{public}s', JSON.stringify(err));
    });
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.warn(DOMAIN, TAG, 'onNewWant: surrogate already alive, reapply long task');
    KeepAliveAbility.running = true;
    this.applyLongTask().catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'reapply on newWant failed: %{public}s', JSON.stringify(err));
    });
  }

  onDestroy(): void {
    hilog.warn(DOMAIN, TAG, 'onDestroy: keep-alive surrogate stopped');
    KeepAliveAbility.running = false;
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
            this.selfDestroy();
          });
      });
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
    // taskKeeping 申请在个别机型会长时间挂住（AppPlugin 侧实测），
    // 裸 await 会静默无任务；3 秒超时后重试，最多 3 次。
    let notification: backgroundTaskManager.ContinuousTaskNotification | null = null;
    let lastErr: Error | null = null;
    for (let i = 0; i < 3; i++) {
      try {
        notification = await Promise.race([
          backgroundTaskManager.startBackgroundRunning(this.context, ['taskKeeping'], agent),
          new Promise<never>((_, reject) => {
            setTimeout(() => reject(new Error('startBackgroundRunning timeout')), 3000);
          })
        ]);
        lastErr = null;
        break;
      } catch (err) {
        lastErr = err as Error;
        hilog.warn(DOMAIN, TAG, 'apply long task attempt %{public}d failed: %{public}s',
          i + 1, JSON.stringify(err));
      }
    }
    if (lastErr) {
      throw lastErr;
    }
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
