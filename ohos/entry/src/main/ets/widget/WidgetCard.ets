/**
 * 保活卡片页面（借鉴 FlClash 鸿蒙版卡片保活思路重写）。
 *
 * 关键机制：系统弹出「添加卡片」预览页渲染本卡片时，onAppear 即触发，
 * 立刻用 postCardAction 的 call 动作拉起隐藏的 KeepAliveAbility 替身。
 * 用户不需要真的把卡片添加到桌面/负一屏，退出预览页即可；
 * 真添加了也一样，卡片出现即拉起替身，点击卡片回到主界面。
 */
@Entry
@Component
struct WidgetCard {
  // 每次预览渲染都 call：form 扩展进程常驻，静态标记会让第二次起
  // 永不拉起替身（关开不弹/保活失效根因之一）。KeepAliveAbility 是
  // singleton，重复 call 只投递 onNewWant，不会多开实例。
  aboutToAppear(): void {
    postCardAction(this, {
      action: 'call',
      abilityName: 'KeepAliveAbility'
    });
  }

  build() {
    Column() {
      Text('Bettboxxx')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .onClick(() => {
      postCardAction(this, {
        action: 'router',
        abilityName: 'EntryAbility'
      });
    })
  }
}
