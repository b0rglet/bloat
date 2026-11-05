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

  Map<String, int> report() => {
    'count': count,
    'bucket_width_micros': bucketMicros,
    'max_micros': maximum,
    'p95_upper_micros': percentile(.95),
    'p99_upper_micros': percentile(.99),
    'over_16667_micros': late,
  };
}
