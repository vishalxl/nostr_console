import 'dart:io';

/// Lightweight profiling helpers. All work is skipped unless --profile is given.
bool gProfile = false;

final Map<String, Stopwatch> _activeTimers = <String, Stopwatch>{};
final List<String> _timingLines = <String>[];

String _memoryLabel() {
  try {
    final int rss = ProcessInfo.currentRss;
    final int peak = ProcessInfo.maxRss;
    if (rss > 0) {
      return 'rss=${(rss / (1024 * 1024)).round()}MB'
          ' peak=${(peak / (1024 * 1024)).round()}MB';
    }
  } catch (_) {}
  return '';
}

void profileStart(String label) {
  if (!gProfile) return;
  _activeTimers[label] = Stopwatch()..start();
}

void profileEnd(String label) {
  if (!gProfile) return;
  final Stopwatch? sw = _activeTimers.remove(label);
  if (sw == null) return;
  sw.stop();
  final String line =
      '${DateTime.now().toIso8601String()}  $label: ${sw.elapsedMilliseconds}ms  ${_memoryLabel()}';
  _timingLines.add(line);
  stderr.writeln('[PROFILE] $line');
}

T profileSync<T>(String label, T Function() body) {
  if (!gProfile) return body();
  profileStart(label);
  try {
    return body();
  } finally {
    profileEnd(label);
  }
}

Future<T> profileAsync<T>(String label, Future<T> Function() body) async {
  if (!gProfile) return body();
  profileStart(label);
  try {
    return await body();
  } finally {
    profileEnd(label);
  }
}

void profileNote(String message) {
  if (!gProfile) return;
  final String line =
      '${DateTime.now().toIso8601String()}  $message  ${_memoryLabel()}';
  _timingLines.add(line);
  stderr.writeln('[PROFILE] $line');
}

void profileDump([String path = 'profile_timings.txt']) {
  if (!gProfile || _timingLines.isEmpty) return;
  File(path).writeAsStringSync('${_timingLines.join('\n')}\n');
}
