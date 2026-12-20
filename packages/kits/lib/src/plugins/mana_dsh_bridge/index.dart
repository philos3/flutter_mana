import 'package:flutter/widgets.dart';

import '../../ui/kit_ui.dart';
import '../builtin_kit.dart';
import 'mana_dsh_bridge.dart';

/// In-app `dsh 诊断` / `DSH Diagnostics` plugin panel for `flutter_mana`.
class ManaDshBridgePlugin extends BuiltinKit {
  ManaDshBridgePlugin({ManaDshBridge? bridge})
    : bridge = bridge ?? ManaDshBridge.instance,
      super(
        name: 'mana_dsh_bridge',
        title: 'DSH Diagnostics',
        chineseTitle: 'dsh 诊断',
        icon: .performance,
      );

  final ManaDshBridge bridge;

  @override
  Widget buildWidget(BuildContext context) {
    return KitWindow(
      name: name,
      initialWidth: 420,
      initialHeight: 460,
      content: _DshDiagnosticsView(bridge: bridge),
    );
  }
}

class _DshDiagnosticsView extends StatelessWidget {
  const _DshDiagnosticsView({required this.bridge});
  final ManaDshBridge bridge;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: bridge,
      builder: (BuildContext context, Widget? child) {
        final perf = bridge.perfSnapshot();
        final diagnoses = bridge.diagnoses;
        final totalMs = perf['totalMs'] as Map<String, double?>;
        return Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                'Route: ${bridge.currentRoute}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Frames: ${perf['frameCount']} (jank ${perf['jankCount']}, '
                'p50 ${totalMs['p50'] ?? '-'}ms, p90 ${totalMs['p90'] ?? '-'}ms) · '
                'Req ${bridge.requestCount} · WS ${bridge.wsCount} · Parse ${bridge.parseCount}',
                style: const TextStyle(fontSize: 11),
              ),
              const SizedBox(height: 10),
              Text(
                'AI Diagnoses (${diagnoses.length})',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Expanded(
                child: diagnoses.isEmpty
                    ? const Center(
                        child: Text(
                          'No diagnoses pushed yet (ext.mana.dsh.pushDiagnoses).',
                          style: TextStyle(fontSize: 12),
                        ),
                      )
                    : ListView.separated(
                        itemCount: diagnoses.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (BuildContext context, int index) {
                          final item = diagnoses[index];
                          final title =
                              (item['title'] ?? item['summary'] ?? 'Issue #${index + 1}')
                                  .toString();
                          final detail =
                              (item['detail'] ?? item['cause'] ?? '').toString();
                          final loc = (item['location'] ?? item['file'] ?? '').toString();
                          return Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: const Color(0x11000000),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  title,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (loc.isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 2),
                                  Text(
                                    loc,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                ],
                                if (detail.isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 4),
                                  Text(
                                    detail,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                ],
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
