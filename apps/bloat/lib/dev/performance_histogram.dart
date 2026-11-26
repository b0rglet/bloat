/// Bounded statistics: 0.1 ms buckets, with a final overflow bucket.
class PerformanceHistogram {
  PerformanceHistogram({this.bucketMicros = 100});
  final int bucketMicros;
  final _buckets = List<int>.filled(1001, 0);
  int count = 0, maximum = 0, late = 0;
  void reset() {
    _buckets.fillRange(0, _buckets.length, 0);
    count = 0;
    maximum = 0;
    late = 0;
  }

  void add(int micros) {
    count++;
    if (micros > maximum) maximum = micros;
    if (micros > 16667) late++;
    _buckets[(micros ~/ bucketMicros).clamp(0, 1000)]++;
  }

  int percentile(double p) {
    final target = (count * p).ceil();
    var total = 0;
    for (var i = 0; i < _buckets.length; i++) {
      total += _buckets[i];
      if (total >= target) return i == 1000 ? maximum : (i + 1) * bucketMicros;
    }
    return maximum;
  }

  Map<String, num> milliseconds() => count == 0
      ? {'count': 0}
      : {
          'count': count,
          'bucket_width_ms': bucketMicros / 1000,
          'p50': percentile(.5) / 1000,
          'p95': percentile(.95) / 1000,
          'p99': percentile(.99) / 1000,
          'max': maximum / 1000,
        };

  Map<String, int> report() => {
    'count': count,
    'bucket_width_micros': bucketMicros,
    'max_micros': maximum,
    'p95_upper_micros': percentile(.95),
    'p99_upper_micros': percentile(.99),
    'over_16667_micros': late,
  };
}

class FramePerformanceHistogram {
  final build = PerformanceHistogram(), raster = PerformanceHistogram();
  int over60Hz = 0, over120Hz = 0;

  void add((int, int) frame) {
    build.add(frame.$1);
    raster.add(frame.$2);
    if (frame.$1 > 16667 || frame.$2 > 16667) over60Hz++;
    if (frame.$1 > 8333 || frame.$2 > 8333) over120Hz++;
  }

  Map<String, Object> report() => {
    'build_ms': build.milliseconds(),
    'raster_ms': raster.milliseconds(),
    'over_16_667_ms': over60Hz,
    'over_8_333_ms': over120Hz,
  };
}
