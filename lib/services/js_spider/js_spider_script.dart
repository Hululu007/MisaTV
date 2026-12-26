import '../../core/logging/log_redact.dart';
import '../../models/vod.dart';

/// 猫源 `.js.md5` 实际指向的脚本在交给 Node 前做最基本的内容校验。
///
/// 部分猫源会把完整的 Node bundle 以 `image/jpeg` 伪装返回，因此这里只校验
/// 实际文本内容；格式不由 URL 扩展名或 HTTP Content-Type 决定。
void validateCatVodScript(String raw, String url) {
  final text = raw.replaceFirst('\uFEFF', '').trim();
  if (text.isEmpty) throw SourceException('猫源 JS 内容为空：${_safeUrl(url)}');
  if (text.startsWith('//bb')) {
    throw SourceException('该猫源是 QuickJS 字节码，无法作为 Node 服务运行');
  }
  final lower = text.toLowerCase();
  if (text.startsWith('<') || lower.startsWith('not found')) {
    throw SourceException('猫源脚本地址返回了网页而不是 JS：${_safeUrl(url)}');
  }
  if (text.contains(String.fromCharCode(0))) {
    throw SourceException('猫源脚本地址返回了二进制内容：${_safeUrl(url)}');
  }
}

String _safeUrl(String url) {
  try {
    final uri = Uri.parse(url);
    return redactUrl(uri.replace(userInfo: '').toString());
  } catch (_) {
    return '（地址无效）';
  }
}
