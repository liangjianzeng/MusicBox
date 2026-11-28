/// 顶部「连不上服务器」横幅的判据回归。
///
/// 真机实录（2026-11-28，老板的手机）：智能体一轮模型回合开着思考要 47–48 秒，客户端
/// `receiveTimeout` 30 秒到点，`isUnreachable` 把这个**慢**当成**连不上** → 红横幅亮起 +
/// 界面切进「可用本地」降级；而降级模式此后一个网络请求都不发，`markOnline` 再也不会被触发，
/// 于是横幅永久挂着 —— 服务器明明活着（同窗口 40 分钟里 76 条模型调用都落了库）。
/// 一个"模型慢"的原因，长出了"离线"和"降级里演假成功"两张假脸。
///
/// 判据只有一条：**没建立起连接才算连不上**。慢就是慢，慢该显示慢，不许谎报断网。
library;

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';

/// 造一个只有"失败类型"的 DioException（requestOptions 是必填的占位参数）。
DioException _d(DioExceptionType t) =>
    DioException(type: t, requestOptions: RequestOptions(path: '/v1/agent/llm'));

void main() {
  group('横幅判据：慢不是断网', () {
    test('服务器响应超时（receiveTimeout）不得算作连不上', () {
      // 这一条就是老板那次：47 秒的模型回合撞 30 秒 receiveTimeout
      expect(ApiClient.isConnectionDown(_d(DioExceptionType.receiveTimeout)),
          isFalse,
          reason: '把慢判成断网 → 横幅谎报 → 界面掉进降级模式');
    });

    test('发送超时（sendTimeout）同样不得算作连不上', () {
      expect(ApiClient.isConnectionDown(_d(DioExceptionType.sendTimeout)),
          isFalse);
    });

    test('真连不上（连接层失败）必须算，横幅该出来', () {
      expect(
        ApiClient.isConnectionDown(_d(DioExceptionType.connectionError)),
        isTrue,
        reason: '真断网时不弹横幅 = 用户对着一个装死的界面',
      );
      expect(
        ApiClient.isConnectionDown(_d(DioExceptionType.connectionTimeout)),
        isTrue,
      );
    });

    test('对"连不上"的**措辞口径**仍保留超时（给用户看的话可以说明白是超时）', () {
      // 两个口径刻意分开：isUnreachable 管文案，isConnectionDown 管横幅。
      // 谁把它们重新合成一个，就会把这次的谎报再引回来。
      final slow = _d(DioExceptionType.receiveTimeout);
      expect(ApiClient.isUnreachable(slow), isTrue,
          reason: '文案上可以说"超时了"，但别因此拉横幅');
      expect(ApiClient.isConnectionDown(slow), isFalse);
    });
  });
}
