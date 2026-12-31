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
  // 防重入：卡片预览/刷新可能多次触发 aboutToAppear，
  // 拉起替身只做一次，避免反复 call 造成预览闪烁循环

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
    .onAppear(() => {
      // v10: 对齐 FlClash——call 必须带 bundleName + params.method，
      // 缺 method 时系统不触发替身 callee，替身可能根本没被拉起。
      postCardAction(this, {
        action: 'call',
        bundleName: 'com.appshub.bettboxxx',
        abilityName: 'KeepAliveAbility',
        params: { method: 'keepAlive' }
      });
    })
    .onClick(() => {
      postCardAction(this, {
        action: 'router',
        abilityName: 'EntryAbility'
      });
    })
  }
}
