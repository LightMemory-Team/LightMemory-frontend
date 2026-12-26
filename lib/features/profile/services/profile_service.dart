import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:image_picker/image_picker.dart';
import '../../../core/constants/api_constants.dart';
import '../../../core/network/auth_headers.dart';
import '../models/user_profile.dart';
import '../models/user_stats.dart';

/// 後端驗證沒過（400），[fields] 是各欄位的錯誤訊息，例如
/// `{'birth_date': ['生日不能是未來的日期']}`
class ProfileValidationException implements Exception {
  final String message;
  final Map<String, List<String>> fields;

  const ProfileValidationException(this.message, this.fields);

  @override
  String toString() => message;
}

/// 會員資料的讀取與修改（/api/users/me/）。
///
/// 沒登入或 token 無效（401）時丟出 [NotLoggedInException]，畫面收到後導回登入。
class ProfileService {
  static const String _meUrl = '${ApiConstants.serverUrl}/api/users/me/';
  static const String _statsUrl =
      '${ApiConstants.serverUrl}/api/users/me/stats/';
  static const String _avatarUrl =
      '${ApiConstants.serverUrl}/api/users/me/avatar/';
  static const Duration _timeout = Duration(seconds: 15);
  static const Duration _uploadTimeout = Duration(seconds: 30);

  /// 後端頭像檔案大小上限：2MB
  static const int maxAvatarBytes = 2 * 1024 * 1024;

  Future<UserProfile> getMe() async {
    final response = await http
        .get(Uri.parse(_meUrl), headers: await authHeaders())
        .timeout(_timeout);
    return UserProfile.fromJson(_parse(response));
  }

  /// 會員統計（連續天數、累計活動天數…），GET /api/users/me/stats/
  Future<UserStats> getStats() async {
    final response = await http
        .get(Uri.parse(_statsUrl), headers: await authHeaders())
        .timeout(_timeout);
    return UserStats.fromJson(_parse(response));
  }

  /// 只送有改的欄位；清空的欄位傳 null
  Future<UserProfile> updateMe(Map<String, dynamic> changes) async {
    final response = await http
        .patch(
          Uri.parse(_meUrl),
          headers: await authHeaders(),
          body: jsonEncode(changes),
        )
        .timeout(_timeout);
    return UserProfile.fromJson(_parse(response));
  }

  /// 上傳／更換會員頭像（POST /api/users/me/avatar/），後端會存至 Firebase Storage，
  /// 成功回傳公開的 `avatar_url`。
  ///
  /// 前端會先檢查格式（JPG／PNG／WebP）與大小（上限 2MB），避免無效檔案浪費上傳時間。
  Future<String> uploadAvatar(XFile picked) async {
    final fileInfo = _resolveAvatarFile(picked);
    final bytes = await picked.readAsBytes();
    if (bytes.length > maxAvatarBytes) {
      throw Exception('頭像照片不能超過 2MB，請換一張小一點的照片');
    }

    final request = http.MultipartRequest('POST', Uri.parse(_avatarUrl));
    request.headers.addAll(await authHeaders(json: false));
    request.files.add(
      http.MultipartFile.fromBytes(
        'avatar',
        bytes,
        filename: fileInfo.filename,
        contentType: fileInfo.mediaType,
      ),
    );

    final streamed = await request.send().timeout(_uploadTimeout);
    final response = await http.Response.fromStream(
      streamed,
    ).timeout(_uploadTimeout);

    try {
      final data = _parse(response, defaultError: '頭像上傳失敗，請稍後再試');
      final avatarUrl = (data['avatar_url'] as String?)?.trim();
      if (avatarUrl == null || avatarUrl.isEmpty) {
        throw Exception('頭像上傳失敗，請稍後再試');
      }
      return avatarUrl;
    } on ProfileValidationException catch (e) {
      final avatarErrors = e.fields['avatar'];
      if (avatarErrors != null && avatarErrors.isNotEmpty) {
        throw Exception(avatarErrors.first);
      }
      throw Exception(e.message);
    }
  }

  /// 移除會員頭像（DELETE /api/users/me/avatar/），成功時後端回傳 204 No Content。
  Future<void> deleteAvatar() async {
    final response = await http
        .delete(Uri.parse(_avatarUrl), headers: await authHeaders(json: false))
        .timeout(_timeout);
    if (response.statusCode == 401) {
      throw const NotLoggedInException();
    }
    if (response.statusCode == 204 ||
        (response.statusCode >= 200 && response.statusCode < 300)) {
      return;
    }
    _parse(response, defaultError: '頭像移除失敗，請稍後再試');
  }

  /// 解析並驗證頭像圖片格式（限 JPEG／PNG／WebP），回傳 Content-Type 與副檔名相符的檔名。
  static ({MediaType mediaType, String filename}) _resolveAvatarFile(
    XFile picked,
  ) {
    final mime = picked.mimeType?.trim().toLowerCase();
    final rawName = picked.name.trim();
    final dot = rawName.lastIndexOf('.');
    final ext = dot == -1 ? '' : rawName.substring(dot + 1).toLowerCase();

    MediaType mediaType;
    if (mime != null && mime.isNotEmpty) {
      if (mime == 'image/jpeg' || mime == 'image/jpg') {
        mediaType = MediaType('image', 'jpeg');
      } else if (mime == 'image/png') {
        mediaType = MediaType('image', 'png');
      } else if (mime == 'image/webp') {
        mediaType = MediaType('image', 'webp');
      } else {
        throw Exception('頭像只支援 JPG、PNG 或 WebP 格式的照片');
      }
    } else if (ext.isNotEmpty) {
      switch (ext) {
        case 'jpg':
        case 'jpeg':
          mediaType = MediaType('image', 'jpeg');
        case 'png':
          mediaType = MediaType('image', 'png');
        case 'webp':
          mediaType = MediaType('image', 'webp');
        default:
          throw Exception('頭像只支援 JPG、PNG 或 WebP 格式的照片');
      }
    } else {
      // Flutter Web 有時選到的檔案沒有副檔名也沒帶 mimeType，預設當 JPEG
      mediaType = MediaType('image', 'jpeg');
    }

    final defaultExt = switch (mediaType.subtype) {
      'png' => 'png',
      'webp' => 'webp',
      _ => 'jpg',
    };
    final hasMatchingExt =
        (mediaType.subtype == 'jpeg' && (ext == 'jpg' || ext == 'jpeg')) ||
        (mediaType.subtype == 'png' && ext == 'png') ||
        (mediaType.subtype == 'webp' && ext == 'webp');
    final filename = hasMatchingExt && rawName.isNotEmpty
        ? rawName
        : 'avatar.$defaultExt';

    return (mediaType: mediaType, filename: filename);
  }

  /// 成功時後端可能回 `{success: true, data: {...}}` 或直接回會員資料，兩種都接；
  /// 失敗時解析 `{success: false, error: {...}}`。
  Map<String, dynamic> _parse(
    http.Response response, {
    String defaultError = '資料暫時無法更新',
  }) {
    if (response.statusCode == 401) {
      throw const NotLoggedInException();
    }

    Map<String, dynamic> json;
    try {
      json =
          jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw Exception('伺服器回應格式錯誤（${response.statusCode}）');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final rawError = json['error'];
      final error = rawError is Map<String, dynamic> ? rawError : null;
      final rawMessage = error?['message'] as String?;
      final message = (rawMessage != null && rawMessage.trim().isNotEmpty)
          ? rawMessage
          : defaultError;
      final rawFields = error?['fields'];
      final fields = rawFields is Map<String, dynamic>
          ? rawFields.map(
              (key, value) => MapEntry(
                key,
                value is List<dynamic>
                    ? value.map((e) => e.toString()).toList()
                    : [value.toString()],
              ),
            )
          : <String, List<String>>{};
      if (response.statusCode == 400) {
        throw ProfileValidationException(message, fields);
      }
      throw Exception(message);
    }

    final data = json['data'];
    return data is Map<String, dynamic> ? data : json;
  }
}
