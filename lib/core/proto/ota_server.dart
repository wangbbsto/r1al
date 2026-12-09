import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

/// 官方固件服务器客户端（对齐官方 `E65E1B95…` fetchFirmware + OTA 状态机 ready()）。
///
/// 接口：POST `https://www.iffrc.com/ffkj/user/ble.php`，form 编码。
///   fun=update（下载）/ updateok（上报完成）/ getinfo（设备信息+新版本）
/// 参数：id（24 位设备ID，特殊替换 535C73EA…→535C75C7…）、vin、isapp（1运行/0BOOT）、
///   pagestart、pagelen；固定 isWeChat=1, isAdmin=0, appVer=5, moveid=0。
/// 基址可用本地存储 "url" 覆盖（自定义服务器）。
class OtaServer {
  static const String defaultHost = 'www.iffrc.com';
  static const String path = '/ffkj/user/ble.php';
  static const Duration timeout =
      Duration(seconds: 15); // 官方 update=15s / getinfo=10s

  OtaServerException? lastError;

  /// 官方 r()：storage "url" 覆盖基址（本地 device_cmd 页域名输入已存该键）。
  static Future<String> baseUrl() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final u = (prefs.getString('url') ?? '').trim();
      if (u.isNotEmpty) {
        final host = u.replaceAll(RegExp(r'[/\\]+\s*$'), '');
        return RegExp(r'^https?://', caseSensitive: false).hasMatch(host)
            ? '$host$path'
            : 'https://$host$path';
      }
    } catch (_) {}
    return 'https://$defaultHost$path';
  }

  /// 官方 id 特殊替换（生产设备ID）
  static String fixId(String id) =>
      id == '535C73EA39E339E3257DFB10' ? '535C75C739E339E3275AFB10' : id;

  static Map<String, Object> common({
    required String fun,
    String? id,
    String? vin,
    int? isapp,
    int? pagestart,
    int? pagelen,
  }) =>
      {
        'fun': fun,
        if (id != null) 'id': fixId(id),
        if (vin != null) 'vin': vin,
        if (isapp != null) 'isapp': isapp,
        if (pagestart != null) 'pagestart': pagestart,
        if (pagelen != null) 'pagelen': pagelen,
        'isWeChat': 1,
        'isAdmin': 0,
        'appVer': 5,
        'moveid': 0,
      };

  static Future<Map<String, dynamic>> post(Map<String, Object> params) async {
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
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{};
    } on TimeoutException {
      throw OtaServerException('请求超时，请稍后重试');
    } on SocketException {
      throw OtaServerException('网络连接失败，请检查网络');
    } on HttpException {
      throw OtaServerException('服务器响应异常');
    } on FormatException {
      throw OtaServerException('服务器返回格式错误');
    } finally {
      client.close(force: true);
    }
  }

  /// getinfo：设备信息 + 新版本（fw_ver_new / bt_ver_new）
  static Future<Map<String, dynamic>> fetchDeviceInfo({
    required String id,
    String vin = '',
  }) =>
      post(common(fun: 'getinfo', id: id, vin: vin));

  /// updateok：升级完成上报
  static Future<Map<String, dynamic>> notifyUpdateOk({
    required String id,
    String vin = '',
    required int isapp,
  }) =>
      post(common(fun: 'updateok', id: id, vin: vin, isapp: isapp));

  /// 官方 ready()：分页拉取固件，hex+CheckCode 校验后拼装为分页格式 blob
  /// （每页 1026B = 2B 序号 + 1024B 数据，可直接喂 OtaController.start）。
  static Future<Uint8List> fetchFirmware({
    required String id,
    String vin = '',
    required int isapp,
    void Function(int got, int total)? onProgress,
  }) async {
    final fullHex = <String>[];
    final fullChk = <int>[];
    var pageStart = 0;
    var noProgress = 0;
    Map<String, dynamic> last = const {};

    while (true) {
      final resp = await post(common(
        fun: 'update',
        id: id,
        vin: vin,
        isapp: isapp,
        pagestart: pageStart,
        pagelen: 0,
      ));
      if (resp['success'] != true) {
        throw OtaServerException(resp['msg']?.toString() ?? '服务器返回失败');
      }
      final pageCount = (resp['PageCount'] as num?)?.toInt() ?? 0;
      if (pageCount <= 0 || pageCount > 4096) {
        throw OtaServerException('固件页数异常（$pageCount）');
      }
      final hex = resp['hex'];
      if (hex is List && hex.isNotEmpty) {
        noProgress = 0;
        final check =
            resp['CheckCode'] is List ? resp['CheckCode'] as List : null;
        for (var i = 0; i < hex.length; i++) {
          fullHex.add('${hex[i]}');
          fullChk.add(check != null && i < check.length
              ? (check[i] as num).toInt()
              : 0);
        }
        onProgress?.call(fullHex.length, pageCount);
      } else {
        // 官方：无进展连续 3 次中止
        if (++noProgress >= 3) {
          throw OtaServerException('固件下载无进展，请检查网络后重试');
        }
      }
      if (fullHex.length >= pageCount) {
        last = resp;
        break;
      }
      pageStart = fullHex.length;
    }
    return assemble(last, fullHex, fullChk);
  }

  /// 官方 ee()：校验页大小（1026）/ 页序号 / CheckCode 累加和 / 总长，再拼接分页格式。
  static Uint8List assemble(
    Map<String, dynamic> resp,
    List<String> hex,
    List<int> chk,
  ) {
    const pageSize = 1026;
    final packSize = (resp['PackSize'] as num?)?.toInt() ?? 0;
    if (packSize != 0 && packSize != pageSize) {
      throw OtaServerException('页大小 $packSize 与协议不符（应为 $pageSize）');
    }
    final pageCount = (resp['PageCount'] as num?)?.toInt() ?? hex.length;
    if (pageCount != hex.length) {
      throw OtaServerException('PageCount($pageCount) 与数据页数(${hex.length})不符');
    }
    final bytesCount = (resp['BytesCount'] as num?)?.toInt() ?? 0;
    final blob = BytesBuilder(copy: false);
    var total = 0;
    for (var i = 0; i < hex.length; i++) {
      final f = hexDecode(hex[i]);
      if (f == null || f.isEmpty) {
        throw OtaServerException('第 $i 页数据为空');
      }
      if (packSize != 0 && f.length != packSize) {
        throw OtaServerException('第 $i 页长度 ${f.length} 与页大小 $packSize 不符');
      }
      final seq = (f[0] << 8) | f[1];
      if (seq != i) {
        throw OtaServerException('第 $i 页序号错误（$seq）');
      }
      var sum = 0;
      for (final b in f) {
        sum = (sum + b) & 0xFFFF;
      }
      if (chk[i] != sum) {
        throw OtaServerException('第 $i 页校验和不符');
      }
      blob.add(f);
      total += f.length;
    }
    if (bytesCount != 0 && total != bytesCount) {
      throw OtaServerException('固件总长度 $total 与声明 $bytesCount 不符');
    }
    final out = blob.toBytes();
    if (detectTag(out) == null) {
      throw OtaServerException('未识别为 TSL 固件镜像（缺少 TSL 标识）');
    }
    return out;
  }

  /// hex 字符串 → 字节（官方 Y()=hexToBytes）
  static Uint8List? hexDecode(String s) {
    final t = s.trim();
    if (t.isEmpty || t.length.isOdd) return null;
    try {
      return Uint8List.fromList(List.generate(t.length ~/ 2,
          (i) => int.parse(t.substring(i * 2, i * 2 + 2), radix: 16)));
    } catch (_) {
      return null;
    }
  }

  /// 官方 te() tag 识别：TSL 标识头 + TSL\d(-BOOT) 名称（前 4KB 内）
  static String? detectTag(Uint8List blob) {
    const mark = [0x02, 0x01, 0x06, 0x03, 0x02, 0xF0, 0xFF];
    var found = -1;
    for (var i = 0; i + mark.length <= blob.length && i < 4096; i++) {
      var ok = true;
      for (var j = 0; j < mark.length; j++) {
        if (blob[i + j] != mark[j]) {
          ok = false;
          break;
        }
      }
      if (ok) {
        found = i + mark.length;
        break;
      }
    }
    if (found < 0) return null;
    final nameBytes = blob.sublist(found, (found + 48).clamp(0, blob.length));
    final name = String.fromCharCodes(nameBytes.takeWhile((b) => b != 0));
    final m = RegExp(r'TSL\d(-BOOT)?').firstMatch(name);
    return m?.group(0);
  }
}

class OtaServerException implements Exception {
  final String message;
  OtaServerException(this.message);
  @override
  String toString() => message;
}
