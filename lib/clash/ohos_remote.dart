import 'dart:async';
import 'dart:io';

import 'package:bett_box/clash/interface.dart';
import 'package:bett_box/common/common.dart';
import 'package:bett_box/utils/frame_codec.dart';

/// 二期：UI 经抽象命名空间 socket 连接 VPN 扩展进程内的 Go 内核。
/// 协议与本地 FFI 完全一致（Action JSON 入、header\npayload 帧出），
/// 只是传输换成 socket；主界面被划掉后扩展内核继续跑，
/// UI 重开重连即可接管控制面（探活接管）。
class ClashOhosRemote extends ClashHandlerInterface
    with AndroidClashInterface {
  static ClashOhosRemote? _instance;
  Socket? _socket;
  Future<Socket?>? _connecting;

  ClashOhosRemote._internal();

  factory ClashOhosRemote() {
    _instance ??= ClashOhosRemote._internal();
    return _instance!;
  }

  Future<Socket?> _connect() {
    if (_socket != null) return Future.value(_socket);
    return _connecting ??= () async {
      try {
        // 抽象命名空间：地址以 \0 开头，无文件 inode，扩展隔离域可达
        final socket = await Socket.connect(
          InternetAddress('\x00bettbox_core_xx', type: InternetAddressType.unix),
          0,
        ).timeout(const Duration(seconds: 3));
        _socket = socket;
        socket.transform(FrameDecoderTransformer()).listen(
          (data) => handleResultMessage(data),
          onError: (Object e) {
            commonPrint.log('core RPC socket error: $e');
            _drop(socket);
          },
          onDone: () => _drop(socket),
        );
        commonPrint.log('core RPC connected to extension kernel');
        return socket;
      } catch (e) {
        commonPrint.log('core RPC connect failed: $e');
        return null;
      } finally {
        _connecting = null;
      }
    }();
  }

  void _drop(Socket socket) {
    if (identical(_socket, socket)) _socket = null;
    abortRequests(socket);
    socket.destroy();
  }

  @override
  Future<bool> preload() async => await _connect() != null;

  @override
  Future<void> sendMessage(String message) async {
    final socket = await _connect();
    if (socket == null) {
      throw StateError('extension kernel RPC unavailable');
    }
    socket.add(FrameCodec.encode(message));
    await socket.flush();
  }

  @override
  Future<void> reStart() async {
    _socket?.destroy();
    _socket = null;
    await _connect();
  }

  @override
  Future<bool> destroy() async {
    _socket?.destroy();
    _socket = null;
    return true;
  }
}
