/// Compares two dotted version strings with optional SemVer pre-release tags.
///
/// Returns < 0 when [a] is older than [b], 0 when equal and > 0 when newer.
/// Pre-release identifiers sort before the corresponding release, so
/// `0.4.0-rc.1 < 0.4.0-rc.2 < 0.4.0`.
int compareVersions(String a, String b) {
  String clean(String value) {
    var text = value.trim();
    if (text.startsWith('v') || text.startsWith('V')) text = text.substring(1);
    final plus = text.indexOf('+');
    if (plus >= 0) text = text.substring(0, plus);
    return text;
  }

  List<String> splitCore(String value) {
    final dash = value.indexOf('-');
    final core = dash >= 0 ? value.substring(0, dash) : value;
    return core.split('.');
  }

  String? preRelease(String value) {
    final dash = value.indexOf('-');
    if (dash < 0 || dash + 1 >= value.length) return null;
    return value.substring(dash + 1);
  }

  int numericPart(String value, int index) {
    final parts = splitCore(value);
    if (index >= parts.length) return 0;
    final digits = RegExp(r'^\d+').firstMatch(parts[index])?.group(0);
    return int.tryParse(digits ?? '') ?? 0;
  }

  final left = clean(a);
  final right = clean(b);
  for (var i = 0; i < 3; i++) {
    final diff = numericPart(left, i) - numericPart(right, i);
    if (diff != 0) return diff;
  }

  final leftPre = preRelease(left);
  final rightPre = preRelease(right);
  if (leftPre == null && rightPre == null) return 0;
  if (leftPre == null) return 1;
  if (rightPre == null) return -1;

  final leftParts = leftPre.split('.');
  final rightParts = rightPre.split('.');
  final count = leftParts.length > rightParts.length
      ? leftParts.length
      : rightParts.length;
  for (var i = 0; i < count; i++) {
    if (i >= leftParts.length) return -1;
    if (i >= rightParts.length) return 1;
    final l = leftParts[i];
    final r = rightParts[i];
    final lNum = int.tryParse(l);
    final rNum = int.tryParse(r);
    if (lNum != null && rNum != null) {
      if (lNum != rNum) return lNum.compareTo(rNum);
      continue;
    }
    if (lNum != null) return -1;
    if (rNum != null) return 1;
    final cmp = l.compareTo(r);
    if (cmp != 0) return cmp;
  }
  return 0;
}
