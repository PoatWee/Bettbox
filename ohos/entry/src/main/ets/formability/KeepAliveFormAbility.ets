import { FormExtensionAbility, formBindingData, formProvider } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import vpnExtension from '@ohos.net.vpnExtension';
import connection from '@ohos.net.connection';
import { KeepAliveStore } from '../keepalive/KeepAliveStore';

const DOMAIN = 0x0001;
const TAG = 'KeepAliveFormAbility';

/**
 * 服务卡片扩展（独立进程）。
 * v8 复活器：主进程被划掉杀掉后，替身（同主进程）也一起死，
 * 没人探活重建。卡片扩展进程独立存活，卡片定时刷新/onUpdateForm
 * 时查快照：RUNNING 但系统 VPN 接口消失且替身心跳过期，
 * 说明主进程已被划掉，按快照配置重拉 VPN 扩展重建隧道。
 * 前提：用户把 Bettboxxx 保活卡片真的添加到桌面/负一屏，
 * 定时刷新才会触发（updateEnabled 已开，30 分钟一轮，
 * 并用 setFormNextRefreshTime 压到最短 5 分钟）。
 */
export default class KeepAliveFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    hilog.warn(DOMAIN, TAG, 'v8 onAddForm: revive check');
    this.reviveCheck('onAddForm');
    return formBindingData.createFormBindingData({});
  }

  onUpdateForm(formId: string): void {
    hilog.warn(DOMAIN, TAG, 'v8 onUpdateForm: revive check');
    this.reviveCheck('onUpdateForm');
    try {
      formProvider.setFormNextRefreshTime(formId, 5, (err: BusinessError) => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'v8 setFormNextRefreshTime failed: %{public}s', JSON.stringify(err));
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'v8 setFormNextRefreshTime threw: %{public}s', JSON.stringify(err));
    }
  }

  onFormEvent(formId: string, message: string): void {
    hilog.warn(DOMAIN, TAG, 'v8 onFormEvent: revive check');
    this.reviveCheck('onFormEvent');
  }

  onRemoveForm(formId: string): void {
    hilog.info(DOMAIN, TAG, 'onRemoveForm: %{public}s', formId);
  }

  private reviveCheck(trigger: string): void {
    try {
      KeepAliveStore.init(this.context.filesDir);
      const snap = KeepAliveStore.read();
      if (snap.runState !== 'RUNNING' || snap.vpnConfig.length === 0) {
        hilog.warn(DOMAIN, TAG, 'v8 revive skip (%{public}s): runState=%{public}s', trigger, snap.runState);
        return;
      }
      if (KeepAliveStore.surrogateAlive()) {
        hilog.warn(DOMAIN, TAG, 'v8 revive skip (%{public}s): surrogate alive', trigger);
        return;
      }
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
        hilog.warn(DOMAIN, TAG, 'v8 revive check (%{public}s): vpnAlive=%{public}s', trigger, `${vpnAlive}`);
        if (vpnAlive) {
          return;
        }
        await vpnExtension.startVpnExtensionAbility({
          bundleName: 'com.appshub.bettboxxx',
          abilityName: 'BettboxVpnAbility',
          parameters: {
            'vpnConfig': snap.vpnConfig,
            'corePayload': snap.corePayload,
            'sessionId': `formrevive_${Date.now()}`
          }
        });
        hilog.warn(DOMAIN, TAG, 'v8 tunnel rebuild requested from form process');
      }).catch((err: Error) => {
        hilog.warn(DOMAIN, TAG, 'v8 revive failed: %{public}s', JSON.stringify(err));
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'v8 reviveCheck threw: %{public}s', JSON.stringify(err));
    }
  }
}
