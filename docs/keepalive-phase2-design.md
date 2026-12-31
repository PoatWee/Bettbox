# Bettboxxx 二期设计：内核迁 VPN 扩展进程

目标：结束后台（划掉最近任务）VPN 还在。借鉴 1.20.3 包机制（替身锚点+快照+探活接管+VpnExtRuntime），代码自写。

## 现状
- 内核 libmeta.so 在主进程 Dart FFI，TUN fd 经抽象 socket SCM_RIGHTS 交主进程。
- core 已预埋 remote 模式：setRemoteMode/invokeActionBuffered/pollEvents，未接线。
- Dart 协议与传输分离：ClashHandlerInterface.invoke + sendMessage 抽象，桌面端已跨进程 socket。
- 状态全进程内静态变量，无快照。

## 目标架构
- VPN 扩展进程：dlopen libmeta.so，setRemoteMode(1)，init/setState/setupConfig，
  TUN fd 本地 startTUN，Go 内置 RPC 服务监听抽象 socket @bettbox_core_<token>，
  帧格式 4 字节小端长度+JSON（复用 FrameCodec 语义），invokeActionBuffered 入、
  pollEvents 出推送。
- UI：ClashOhosRemote 实现 sendMessage over 抽象 socket；VPN 未启动时保留本地
  核心离线操作，连接时切远程（双实例一致性靠 setup 重放）。
- KeepAliveStore 快照：runState/配置 payload/hidden/控制器地址落盘，
  替身心跳时间戳落盘，弹卡按真实存活判断；替身周期探活 RPC/控制器，
  隧道活接管、死按快照重拉扩展重建。
- external-controller：读取用户 profile 配置值，不写死 127.0.0.1:9090；
  profile 未写时才用应用设置。端口占用与配置一致。

## 阶段
1. 快照/心跳/hidden 落盘 + external-controller 读配置。构建验证。
2. 原生宿主 entry.cpp dlopen + Go RPC 服务 + 扩展内启动内核/TUN，失败回退 fd 交接。
3. Dart 远程客户端 + 启动时序重排 + 断线重连重放。
4. 替身探活接管重建闭环。

真机未验证不宣称保活做到。签名 Profile 需 READ_PASTEBOARD +
KEEP_BACKGROUND_RUNNING_SYSTEM ACL，包名 com.appshub.bettboxxx。
