import 'desktop_acceptance.dart';
import 'profile_measurement.dart';

Map<String, dynamic> retentionReport({
  required ProfileMeasurement result,
  required String mode,
  required int seconds,
  required bool media,
  Map<String, int>? counts,
  int outageInterval = 300,
}) {
  final start = object(result.markers['start']),
      end = object(result.markers['end']),
      filtered = measuredSamples(
        result.samples,
        object(result.markers['start']),
        object(result.markers['end']),
      );
  final report = <String, dynamic>{
    'completed': true,
    'mode': mode,
    'workload': counts != null
        ? 'real_encrypted_growing_account'
        : media
        ? 'real_encrypted_media_retention'
        : 'real_encrypted_matrix_fixed_retention',
    'binding': 'WidgetsFlutterBinding',
    'start': start,
    'end': end,
    'media': result.markers['media'],
    'growth': result.markers['growth'],
    'peer_counts': counts,
    'summary': resourceSummary(filtered, retention: true, seconds: seconds),
    'resources': filtered,
    'foreground_inspections': result.inspections,
    'native_lock': readJson(atRoot('packages/bloat_matrix/dnix.lock')),
  };
  report['foreground_uninterrupted'] =
      end['native_focus_loss_count'] == 0 &&
      (end['focus_recoveries'] == null ||
          end['focus_recoveries'] == false ||
          end['focus_recoveries'] == 0 ||
          end['focus_recoveries'] is List &&
              (end['focus_recoveries'] as List).isEmpty) &&
      result.inspections.every(
        (value) =>
            value['foreground_matches'] == true &&
            value['desktop_available'] == true &&
            value['recovery_attempted'] != true,
      );
  final budget = <String, dynamic>{
    'period_micros': 16667,
    'required_fraction': .99,
  };
  for (final kind in ['builds', 'rasters']) {
    final values = object(end[kind]), count = values['count'] as num;
    budget['${kind}_fraction'] = count > 0
        ? 1 - (values['over_16667_micros'] as num) / count
        : 0;
  }
  budget['passed'] = [
    'builds',
    'rasters',
  ].every((kind) => (budget['${kind}_fraction'] as num) >= .99);
  report['frame_budget'] = budget;
  if (counts != null) {
    final observed = object(result.markers['growth'] ?? {});
    report['growing_workload_passed'] =
        observed['texts_painted'] == counts['text'] &&
        observed['thread_replies_painted'] == counts['thread'] &&
        observed['outage_queue_roundtrips'] == counts['queue_audits'] &&
        (observed['exact_search_targets_painted'] as num? ?? 0) > 0 &&
        (counts['thread'] ?? 0) > 0 &&
        (seconds < outageInterval || (counts['queue_audits'] ?? 0) > 0);
  }
  report['runtime_errors_passed'] =
      end['framework_errors'] == 0 && end['unhandled_async_errors'] == 0;
  report['passed'] =
      report['runtime_errors_passed'] == true &&
      report['foreground_uninterrupted'] == true &&
      budget['passed'] == true &&
      (report['growing_workload_passed'] ?? true) == true;
  return report;
}
