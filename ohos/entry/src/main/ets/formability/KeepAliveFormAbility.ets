import { FormExtensionAbility } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0001;
const TAG = 'KeepAliveFormAbility';

/**
 * 服务卡片扩展：本身不做事。
 * 卡片的保活拉起逻辑在 ets/widget/WidgetCard.ets 的 onAppear 里，
 * 系统渲染卡片预览时即触发 postCardAction 拉起 KeepAliveAbility。
 */
export default class KeepAliveFormAbility extends FormExtensionAbility {
  onAddForm(want: Record<string, Object>): string {
    hilog.info(DOMAIN, TAG, 'onAddForm');
    return '';
  }

  onRemoveForm(formId: string): void {
    hilog.info(DOMAIN, TAG, 'onRemoveForm: %{public}s', formId);
  }
}
