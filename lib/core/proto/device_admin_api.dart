import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// 官方设备管理接口（对齐小程序 `C2318397…js` 的 request）。
///
/// 同一入口 `POST /ffkj/user/ble.php`，form 编码：
/// `fun=deviceSelect/goDefault/goBlacklist/goBlacklistExit/getBetaTestCode/getExperimentCode`
/// 加 `id` 或 `vin`、可选 `remarks`，固定
/// `isWeChat=1, isAdmin=0, appVer=5, moveid=0`。
///
/// 域名读取本机 `url`（官方一致），并兼容旧版写入的 `server_url`。
class DeviceAdminApi {
  DeviceAdminApi._();

  static const String defaultHost = 'www.iffrc.com';
  static const String path = '/ffkj/user/ble.php';
  static const Duration requestTimeout = Duration(seconds: 10);

  /// 官方生产设备 ID 特殊替换。
  static String fixId(String id) =>
      id.toUpperCase() == '535C73EA39E339E3257DFB10'
          ? '535C75C739E339E3275AFB10'
          : id;

  /// 基址：`url` 优先，旧键 `server_url` 自动迁移；无协议补 https。
  static Future<String> baseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    var raw = (prefs.getString('url') ?? '').trim();
    if (raw.isEmpty) {
      raw = (prefs.getString('server_url') ?? '').trim();
      if (raw.isNotEmpty) await prefs.setString('url', raw);
    }
    if (raw.isEmpty) return 'https://$defaultHost$path';
    final host = raw.replaceFirst(RegExp(r'[/\\]+$'), '');
    return RegExp(r'^https?://', caseSensitive: false).hasMatch(host)
        ? '$host$path'
        : 'https://$host$path';
  }

  static Future<Map<String, dynamic>> post({
    required String fun,
    String? id,
    String? vin,
    String? remarks,
    Duration timeout = requestTimeout,
  }) async {
    final params = <String, Object>{
      'fun': fun,
      if (id != null && id.isNotEmpty) 'id': fixId(id),
      if (vin != null && vin.isNotEmpty) 'vin': vin,
      if (remarks != null) 'remarks': remarks,
      'isWeChat': 1,
      'isAdmin': 0,
      'appVer': 5,
      'moveid': 0,
    };
    final body = params.entries
        .map((e) => '${e.key}=${Uri.encodeQueryComponent('${e.value}')}')
        .join('&');
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req =
          await client.postUrl(Uri.parse(await baseUrl())).timeout(timeout);
      req.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
      req.add(utf8.encode(body));
      final resp = await req.close().timeout(timeout);
      final text = await utf8.decodeStream(resp).timeout(timeout);
      if (resp.statusCode >= 500) {
        throw DeviceAdminException('服务器暂不可用（${resp.statusCode}）');
      }
      if (text.trim().isEmpty) return <String, dynamic>{};
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{};
    } on TimeoutException {
      throw DeviceAdminException('请求超时，请稍后重试');
    } on SocketException {
      throw DeviceAdminException('网络连接失败，请检查网络');
    } on HttpException {
      throw DeviceAdminException('服务器响应异常');
    } on FormatException {
      throw DeviceAdminException('服务器返回格式错误');
    } finally {
      client.close(force: true);
    }
  }
}

class DeviceAdminException implements Exception {
  final String message;
  DeviceAdminException(this.message);
  @override
  String toString() => message;
}
